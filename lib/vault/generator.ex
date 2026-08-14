defmodule Vault.Generator do
  @moduledoc """
  Timer-driven GenServer orchestrating the reserve proof generation cycle.

  Every interval: capture snapshot -> self-attest -> sign -> evaluate ->
  publish to configured publishers.

  ## Configuration

      Vault.Generator.start_link(
        source: MyApp.VaultSource,
        publishers: [MyApp.NostrPublisher, Vault.Publisher.JSONFile],
        interval_ms: 600_000,
        data_dir: "/data"
      )

  ## Security

  The Ed25519 signing key is held in GenServer state and persisted to
  disk at `{data_dir}/keys/vault_generator.key` with `0600` permissions.

  By default the key is written in plaintext; calling applications
  that have an at-rest cipher available SHOULD pass a `:cipher` opt:

      Vault.Generator.start_link(
        ...,
        cipher: {&MyApp.encrypt/1, &MyApp.decrypt/1}
      )

  When set, the encrypt fn wraps the serialised key on persist and
  the decrypt fn unwraps it on load. Both must return `{:ok, binary}`
  on success or `{:error, reason}` on failure. A decrypt failure
  raises rather than silently regenerating, so a tampered or
  unreadable key file forces operator attention rather than a silent
  identity rotation.

  The key is also visible via `:sys.get_state/1` and in crash dumps;
  `format_status/2` redacts the in-memory copy. The key tuple is
  additionally held in `:persistent_term` (so federation peers can
  attest without queueing behind a proof cycle) — readable by any
  process on the node. Acceptable on a single-tenant node running
  only trusted code; do not co-locate untrusted workloads.
  """

  use GenServer

  alias Vault.{Attestation, Detector, Proof, Snapshot}

  require Logger

  @default_interval_ms 10 * 60 * 1_000
  @max_history 100
  @proofs_table Vault.Generator
  @proofs_dets Vault.Generator.Durable

  # --- Public API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the most recently generated proof. Lock-free ETS read."
  @spec latest() :: Proof.t() | nil
  def latest do
    case :ets.lookup(@proofs_table, :latest) do
      [{:latest, proof}] -> proof
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Returns the current reserve status."
  @spec status(GenServer.server()) :: Detector.status()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @doc """
  Returns the issuing node's Ed25519 public key as a binary, so
  verifiers can check the `threshold_signature` on each proof
  against `Proof.canonical_bytes/1`.
  """
  @spec guardian_pubkey(GenServer.server()) :: {:ok, binary()} | {:error, :not_available}
  def guardian_pubkey(server \\ __MODULE__) do
    case read_guardian_key(server) do
      {_id, _priv, pub} -> {:ok, pub}
      nil -> {:error, :not_available}
    end
  end

  @doc """
  Signs an arbitrary snapshot with the local guardian's Ed25519 key
  and returns a `Vault.Attestation`. Used by federation peers to
  endorse another guardian's snapshot during attestation collection:
  the peer verifies the snapshot independently against its own
  source, then calls this helper to produce a signed endorsement.

  Returns `{:error, :not_available}` if the local guardian key has
  not been loaded yet.
  """
  @spec attest_snapshot(GenServer.server(), Snapshot.t()) ::
          {:ok, Attestation.t()} | {:error, :not_available}
  def attest_snapshot(server \\ __MODULE__, %Snapshot{} = snapshot) do
    case read_guardian_key(server) do
      {id, priv, _pub} -> {:ok, Attestation.create({id, priv}, snapshot)}
      nil -> {:error, :not_available}
    end
  end

  # Guardian key is published to persistent_term in `init/1` and
  # erased in `terminate/2`; `attest_snapshot/2` and `guardian_pubkey/1`
  # read it directly so they don't queue behind the Generator's
  # own proof cycle. Keyed by registered name for multi-instance safety.
  defp guardian_key_pt_key(name) when is_atom(name), do: {__MODULE__, name, :guardian_key}

  defp guardian_key_pt_key(pid) when is_pid(pid) do
    name =
      case Process.info(pid, :registered_name) do
        {:registered_name, n} when is_atom(n) -> n
        _other -> __MODULE__
      end

    {__MODULE__, name, :guardian_key}
  end

  defp read_guardian_key(server) do
    :persistent_term.get(guardian_key_pt_key(server), nil)
  end

  @doc "Returns proof history (most recent first). Lock-free ETS read."
  @spec history(non_neg_integer()) :: [Proof.t()]
  def history(limit \\ 20) do
    # Walk backwards from the most recent integer key. :latest is an
    # atom which sorts after integers in :ordered_set, so skip it.
    start_key =
      case :ets.last(@proofs_table) do
        :latest -> :ets.prev(@proofs_table, :latest)
        key -> key
      end

    @proofs_table
    |> collect_recent(start_key, limit, [])
    |> Enum.reverse()
  rescue
    ArgumentError -> []
  end

  defp collect_recent(_table, :"$end_of_table", _remaining, acc), do: acc
  defp collect_recent(_table, _key, 0, acc), do: acc
  defp collect_recent(_table, :latest, _remaining, acc), do: acc

  defp collect_recent(table, key, remaining, acc) when is_atom(key) do
    # Skip non-integer keys (like :latest)
    collect_recent(table, :ets.prev(table, key), remaining, acc)
  end

  defp collect_recent(table, key, remaining, acc) do
    case :ets.lookup(table, key) do
      [{_ts, proof}] ->
        collect_recent(table, :ets.prev(table, key), remaining - 1, [proof | acc])

      _other ->
        collect_recent(table, :ets.prev(table, key), remaining, acc)
    end
  end

  @doc "Triggers an immediate proof generation cycle."
  @spec generate_now(GenServer.server()) :: :ok | {:error, :overloaded}
  def generate_now(server \\ __MODULE__) do
    pid = if is_pid(server), do: server, else: Process.whereis(server)

    case pid && Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len > 10 ->
        {:error, :overloaded}

      _other ->
        GenServer.cast(server, :generate_now)
    end
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    source = Keyword.fetch!(opts, :source)
    publishers = Keyword.get(opts, :publishers, [])
    attestation_collector = Keyword.get(opts, :attestation_collector, nil)
    # Minimum attestation count required to publish. Default 1 =
    # "self-attestation is sufficient" (backward-compat for single-
    # node deployments). Federated deployments MUST override to
    # their true threshold (2 for a 2-of-3 federation) — otherwise a
    # partitioned or compromised peer's refusal has no gate: the
    # cycle publishes a self-signed proof.
    attestation_threshold = Keyword.get(opts, :attestation_threshold, 1)
    # Optional %{guardian_id => ed25519_pubkey} registry. When set,
    # collected peer attestations are signature-verified against it
    # BEFORE they count toward the threshold — a compromised collector
    # cannot fabricate quorum. When unset, collector attestations are
    # counted unverified (legacy behavior).
    guardian_pubkeys = Keyword.get(opts, :guardian_pubkeys, nil)
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    data_dir = Keyword.get(opts, :data_dir, "data")
    dets_file = Keyword.get(opts, :dets_file)
    keys_dir = Keyword.get(opts, :keys_dir)
    halt_check = Keyword.get(opts, :halt_check)
    cipher = Keyword.get(opts, :cipher)

    guardian_key = load_or_generate_key(keys_dir || Path.join(data_dir, "keys"), cipher)
    signer = Keyword.get(opts, :signer, &default_signer/2)

    :persistent_term.put(guardian_key_pt_key(name), guardian_key)

    table =
      if :ets.whereis(@proofs_table) == :undefined do
        :ets.new(@proofs_table, [:named_table, :protected, :ordered_set, read_concurrency: true])
      else
        @proofs_table
      end

    open_and_restore_proofs(dets_file || Path.join(data_dir, "vault_proofs.dets"), table)
    schedule_cycle(interval)

    {:ok,
     %{
       name: name,
       source: source,
       publishers: publishers,
       interval_ms: interval,
       data_dir: data_dir,
       guardian_key: guardian_key,
       signer: signer,
       attestation_collector: attestation_collector,
       attestation_threshold: attestation_threshold,
       guardian_pubkeys: guardian_pubkeys,
       halt_check: halt_check,
       generating: false,
       reserve_status: :healthy,
       table: table
     }}
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    {:reply, state.reserve_status, state}
  end

  @impl GenServer
  def handle_cast(:generate_now, %{generating: true} = state) do
    {:noreply, state}
  end

  def handle_cast(:generate_now, state) do
    {:noreply, run_proof_cycle(state)}
  end

  @impl GenServer
  def handle_info(:run_cycle, %{generating: true} = state) do
    schedule_cycle(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(:run_cycle, state) do
    state =
      if state.halt_check && state.halt_check.() == :halted do
        Logger.debug("Generator: skipping proof cycle (system halted)")
        state
      else
        run_proof_cycle(state)
      end

    schedule_cycle(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    :persistent_term.erase(guardian_key_pt_key(state.name))

    if :dets.info(@proofs_dets) != :undefined do
      :dets.close(@proofs_dets)
    end

    :ok
  end

  @impl GenServer
  def format_status(_reason, [pdict, state]) do
    [pdict, %{state | guardian_key: :redacted}]
  end

  # --- Private ---

  defp run_proof_cycle(state) do
    state = %{state | generating: true}

    try do
      snapshot = Snapshot.capture(state.source)
      proof = Proof.new(snapshot)

      {guardian_id, privkey, _pubkey} = state.guardian_key
      attestation = Attestation.create({guardian_id, privkey}, snapshot)
      proof = Proof.add_attestation(proof, attestation)

      # Collect attestations from federation peers if collector is configured.
      # Falls back to self-signed proof if no collector or if collection fails.
      proof = collect_peer_attestations(proof, snapshot, state)

      # Gate publication on the configured attestation threshold. In
      # 2-of-3 federated deployments this must be `2`; a partitioned
      # or refusing peer then produces `attestation_count: 1` and
      # publication is refused (the previous `sufficient_attestations?/2`
      # was defined on Proof but never called). Fail-closed: no
      # proof beats a self-attested one during quorum loss.
      unless Proof.sufficient_attestations?(proof, state.attestation_threshold) do
        Logger.warning(
          "Generator: refusing to publish, reason=insufficient_attestations, " <>
            "have=#{map_size(proof.attestations)}, need=#{state.attestation_threshold}"
        )

        throw(
          {:insufficient_attestations, map_size(proof.attestations), state.attestation_threshold}
        )
      end

      {:ok, proof} = Proof.transition(proof, :signing)

      proof =
        case state.signer.(proof, state.guardian_key) do
          {:ok, signature} ->
            %{proof | threshold_signature: signature}

          {:error, reason} ->
            Logger.warning("Generator: signer rejected proof: #{inspect(reason)}")
            throw({:signer_rejected, reason})
        end

      {reserve_status, transition} =
        Detector.evaluate_transition(snapshot, state.reserve_status)

      log_transition(transition, reserve_status, snapshot)

      # Transition to :published before storing so inline EventBus
      # subscribers that read history from the :proof_generated event see
      # the fresh proof without having to wait for the next tick.
      {:ok, proof} = Proof.transition(proof, :published)
      store_proof(proof, state.table)

      # Now run publishers. They may return an augmented proof (with
      # publish_ref) or a failed proof (if all publishers failed).
      proof = publish_to_channels(proof, state.publishers)
      store_proof(proof, state.table)

      ratio_str = format_ratio(snapshot.reserve_ratio)
      attestation_count = map_size(proof.attestations)

      Logger.info(
        "Generator: reserve proof generated: ratio=#{ratio_str}, status=#{reserve_status}, attestations=#{attestation_count}"
      )

      %{state | generating: false, reserve_status: reserve_status}
    rescue
      error ->
        Logger.error(
          "Generator: proof cycle failed: #{inspect(error)}\n#{Exception.format_stacktrace(__STACKTRACE__)}"
        )

        %{state | generating: false}
    catch
      :throw, {:signer_rejected, _reason} ->
        %{state | generating: false}

      :throw, {:insufficient_attestations, _have, _need} ->
        %{state | generating: false}
    end
  end

  defp collect_peer_attestations(proof, _snapshot, %{attestation_collector: nil}), do: proof

  defp collect_peer_attestations(proof, snapshot, state) do
    case state.attestation_collector.collect(snapshot) do
      {:ok, attestations} when is_list(attestations) ->
        Enum.reduce(attestations, proof, fn att, acc ->
          if trusted_attestation?(att, state.guardian_pubkeys) do
            Proof.add_attestation(acc, att)
          else
            Logger.warning(
              "Generator: dropping unverifiable attestation, guardian_id=#{inspect(Map.get(att, :guardian_id))}"
            )

            acc
          end
        end)

      {:error, reason} ->
        Logger.warning("Generator: peer attestation collection failed: #{inspect(reason)}")
        proof
    end
  rescue
    error ->
      Logger.warning("Generator: peer attestation collection error: #{inspect(error)}")
      proof
  end

  # No registry configured: legacy behavior — collector attestations are
  # counted unverified.
  defp trusted_attestation?(_attestation, nil), do: true

  # With a guardian registry, an attestation counts only if its
  # guardian is known AND the signature verifies against the registered
  # pubkey. Otherwise a compromised collector could fabricate quorum.
  defp trusted_attestation?(%Attestation{} = att, guardian_pubkeys) do
    case Map.fetch(guardian_pubkeys, att.guardian_id) do
      {:ok, pubkey} -> match?({:ok, _}, Attestation.verify(att, pubkey))
      :error -> false
    end
  end

  # Proof is already in :published state when this is called. Fans out
  # to configured publishers and returns either the same proof (with a
  # publish_ref if a publisher attached one) or a :failed proof if all
  # publishers failed.
  defp publish_to_channels(proof, []), do: proof

  defp publish_to_channels(proof, publishers) do
    results =
      Enum.map(publishers, fn publisher ->
        try do
          publisher.publish(proof)
        rescue
          error -> {:error, {publisher, error}}
        catch
          # A publisher implemented as a GenServer.call can raise :exit
          # (`{:noproc, _}`, `{:timeout, _}`, etc.) when its server is
          # mid-restart. Without this catch the exit propagates past the
          # rescue, kills the Generator, and after three crashes inside
          # five seconds the supervisor's max_restarts trips and the
          # whole reserves subtree comes down. Treating an exited
          # publisher as a failed publish lets the cycle continue and
          # the supervisor's rest_for_one bring the publisher back on
          # its own schedule.
          kind, reason -> {:error, {publisher, {:publisher_exit, kind, reason}}}
        end
      end)

    any_success? = Enum.any?(results, &match?({:ok, _ref}, &1))

    if any_success? do
      ref =
        Enum.find_value(results, fn
          {:ok, ref} -> ref
          _error -> nil
        end)

      %{proof | publish_ref: ref}
    else
      Logger.warning("Generator: all publishers failed")
      {:ok, failed} = Proof.transition(proof, :failed)
      failed
    end
  end

  defp log_transition(:unchanged, _status, _snapshot), do: :ok

  defp log_transition(:degraded, status, snapshot) do
    Logger.warning(
      "Detector: reserve status degraded to #{status}: " <>
        "ratio=#{format_ratio(snapshot.reserve_ratio)}, " <>
        "deficit=#{Snapshot.deficit(snapshot)}"
    )
  end

  defp log_transition(:recovered, status, snapshot) do
    Logger.info(
      "Detector: reserve recovered to #{status}: " <>
        "ratio=#{format_ratio(snapshot.reserve_ratio)}"
    )
  end

  defp store_proof(proof, table) do
    ts = DateTime.to_unix(proof.snapshot.captured_at, :microsecond)
    :ets.insert(table, {ts, proof})
    :ets.insert(table, {:latest, proof})
    persist_proof(ts, proof)
    evict_old_proofs(table)
  end

  defp persist_proof(ts, proof) do
    :dets.insert(@proofs_dets, {ts, proof})
    :dets.insert(@proofs_dets, {:latest, proof})
    :dets.sync(@proofs_dets)
  rescue
    _error -> :ok
  end

  defp evict_old_proofs(table) do
    # :ordered_set keys are sorted. Size includes the :latest entry.
    size = :ets.info(table, :size) - 1

    if size > @max_history do
      evict_oldest(table, size - @max_history)

      if :dets.info(@proofs_dets) != :undefined do
        :dets.sync(@proofs_dets)
      end
    end
  end

  defp evict_oldest(_table, 0), do: :ok

  defp evict_oldest(table, remaining) do
    # Walk from first key (smallest integer = oldest).
    # Atoms sort AFTER integers in :ordered_set, so :latest is at the end.
    case :ets.first(table) do
      :"$end_of_table" ->
        :ok

      key when is_integer(key) ->
        :ets.delete(table, key)
        dets_delete(key)
        evict_oldest(table, remaining - 1)

      _non_integer ->
        :ok
    end
  end

  # Keep the durable store bounded alongside the in-memory one — an
  # unbounded DETS file grows forever and slows boot restores.
  defp dets_delete(key) do
    if :dets.info(@proofs_dets) != :undefined do
      :dets.delete(@proofs_dets, key)
    end
  end

  defp open_and_restore_proofs(dets_path, table) do
    File.mkdir_p!(Path.dirname(dets_path))
    string_dets_path = dets_path
    dets_path = String.to_charlist(dets_path)

    case :dets.open_file(@proofs_dets, file: dets_path, type: :set) do
      {:ok, _ref} ->
        # Restrict the proofs file to owner-only so a hostile-provider
        # filesystem snapshot can't read the durable proof history.
        File.chmod(string_dets_path, 0o600)

        restored =
          :dets.foldl(
            fn {key, proof}, count ->
              :ets.insert(table, {key, proof})
              count + 1
            end,
            0,
            @proofs_dets
          )

        if restored > 0 do
          Logger.info("Generator: restored #{restored} proofs from disk")
        end

      {:error, reason} ->
        Logger.error("Generator: failed to open proofs DETS: #{inspect(reason)}")
    end
  rescue
    error ->
      Logger.error("Generator: proof restoration failed: #{inspect(error)}")
  end

  defp schedule_cycle(interval_ms) do
    Process.send_after(self(), :run_cycle, interval_ms)
  end

  defp load_or_generate_key(keys_dir, cipher) do
    if String.contains?(keys_dir, "..") do
      raise ArgumentError, "keys_dir must not contain path traversal (..): #{keys_dir}"
    end

    key_path = Path.join(keys_dir, "vault_generator.key")

    # Plaintext Ed25519 key tuple should be ~120 bytes serialized; an
    # encrypted blob from a typical AES-256-GCM cipher tacks on a few
    # dozen more for IV + tag. 4KB upper bound covers both with margin
    # while still rejecting deserialisation of crafted payloads.
    case File.read(key_path) do
      {:ok, data} when byte_size(data) > 4096 ->
        raise "Generator: refusing to start; key file at #{key_path} is suspiciously " <>
                "large (#{byte_size(data)} bytes). Investigate before clearing."

      {:ok, data} ->
        decode_key!(data, cipher, key_path)

      {:error, :enoent} ->
        generate_new_key(key_path, cipher)

      {:error, reason} ->
        raise "Generator: refusing to start; could not read key file at #{key_path} " <>
                "(#{inspect(reason)})"
    end
  end

  defp decode_key!(data, nil, _key_path) do
    :erlang.binary_to_term(data, [:safe])
  end

  defp decode_key!(data, {_encrypt, decrypt}, key_path) do
    case decrypt.(data) do
      {:ok, plaintext} ->
        :erlang.binary_to_term(plaintext, [:safe])

      {:error, reason} ->
        raise "Generator: refusing to start; key file at #{key_path} would not decrypt " <>
                "(#{inspect(reason)}). Silently regenerating would replace the published " <>
                "guardian identity that historical proofs are signed against."
    end
  end

  defp generate_new_key(key_path, cipher) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    guardian_id = binary_part(:crypto.hash(:sha256, pub), 0, 16)
    key = {guardian_id, priv, pub}

    key_path |> Path.dirname() |> File.mkdir_p!()
    File.write!(key_path, encode_key!(key, cipher))
    File.chmod!(key_path, 0o600)

    Logger.info("Generator: generated new signing key")
    key
  end

  defp encode_key!(key, nil) do
    :erlang.term_to_binary(key)
  end

  defp encode_key!(key, {encrypt, _decrypt}) do
    case encrypt.(:erlang.term_to_binary(key)) do
      {:ok, ciphertext} ->
        ciphertext

      {:error, reason} ->
        raise "Generator: could not encrypt new key (#{inspect(reason)})"
    end
  end

  defp default_signer(proof, {_guardian_id, privkey, _pubkey}) do
    canonical = Proof.canonical_bytes(proof)
    signature = :crypto.sign(:eddsa, :none, canonical, [privkey, :ed25519])
    {:ok, signature}
  end

  defp format_ratio(:infinity), do: "infinity"

  defp format_ratio(ratio) when is_number(ratio),
    do: Float.to_string(Float.round(ratio * 1.0, 4))
end
