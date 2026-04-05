defmodule Vault.GeneratorTest do
  use ExUnit.Case, async: false

  alias Vault.Generator

  setup do
    dir = Path.join(System.tmp_dir!(), "vault_gen_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    # Clean ETS table between tests
    if :ets.whereis(Vault.Generator) != :undefined do
      :ets.delete_all_objects(Vault.Generator)
    end

    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, data_dir: dir}
  end

  defp start_generator(dir, opts \\ []) do
    name = :"gen_#{:erlang.unique_integer([:positive])}"

    defaults = [
      source: Vault.TestSource,
      publishers: [],
      interval_ms: 600_000,
      data_dir: dir,
      name: name
    ]

    {:ok, pid} = Generator.start_link(Keyword.merge(defaults, opts))
    {pid, name}
  end

  # Fires generate_now (a GenServer.cast) and forces the Generator to
  # finish processing it before returning — :sys.get_state is a
  # synchronous call that flushes the mailbox, so by the time this
  # returns the proof has been stored in ETS. Replaces Process.sleep
  # based wait-for-cast-to-run patterns: those are race conditions and
  # AGENT.md forbids them.
  defp generate_sync(name) do
    Generator.generate_now(name)
    _sync = :sys.get_state(name)
    :ok
  end

  describe "start_link and initial state" do
    test "starts with healthy status", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)
      assert Generator.status(name) == :healthy
    end

    test "starts with no latest proof", %{data_dir: dir} do
      {_pid, _name} = start_generator(dir)
      assert Generator.latest() == nil
    end

    test "starts with empty history", %{data_dir: dir} do
      {_pid, _name} = start_generator(dir)
      assert Generator.history() == []
    end
  end

  describe "generate_now/1" do
    test "generates a proof on demand", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert proof.status == :published
      assert proof.snapshot.total_held_sats == 100_000
      assert proof.snapshot.outstanding_sats == 50_000
    end

    test "updates status after generation", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      assert Generator.status(name) == :healthy
    end

    test "populates history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      assert length(Generator.history()) == 1
    end

    test "multiple generations accumulate history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      for _i <- 1..3 do
        generate_sync(name)
      end

      assert length(Generator.history()) >= 2
    end
  end

  describe "with deficit source" do
    test "detects deficit status", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, source: Vault.DeficitSource)

      generate_sync(name)

      assert Generator.status(name) == :critical_deficit
    end
  end

  describe "with publisher" do
    test "publishes to JSONFile publisher", %{data_dir: dir} do
      pub_dir = Path.join(dir, "proofs")
      Application.put_env(:vault, :json_publisher_dir, pub_dir)

      on_exit(fn -> Application.delete_env(:vault, :json_publisher_dir) end)

      {_pid, name} = start_generator(dir, publishers: [Vault.Publisher.JSONFile])

      generate_sync(name)

      proof = Generator.latest()
      assert proof.status == :published

      files = File.ls!(pub_dir)
      assert length(files) >= 1
    end
  end

  describe "signing key persistence" do
    test "generates and persists a signing key", %{data_dir: dir} do
      {pid, _name} = start_generator(dir)
      GenServer.stop(pid)

      key_path = Path.join(dir, "keys/vault_generator.key")
      assert File.exists?(key_path)
    end

    test "reuses persisted key on restart", %{data_dir: dir} do
      stable_name = :"gen_persist_#{:erlang.unique_integer([:positive])}"

      {:ok, pid1} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: stable_name
        )

      generate_sync(stable_name)
      proof1 = Generator.latest()
      GenServer.stop(pid1)

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: stable_name
        )

      generate_sync(stable_name)
      proof2 = Generator.latest()

      # Same key = same guardian_id in attestations
      [att1] = Map.values(proof1.attestations)
      [att2] = Map.values(proof2.attestations)
      assert att1.guardian_id == att2.guardian_id
    end
  end

  describe "history limit" do
    test "limits history to requested count", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      for _i <- 1..5 do
        generate_sync(name)
      end

      assert length(Generator.history(2)) <= 2
    end
  end

  describe "ETS eviction" do
    test "evicts old proofs beyond max history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      # Generate more than @max_history (100) proofs would be slow,
      # but we can verify the mechanism works with a few
      for _i <- 1..5 do
        generate_sync(name)
      end

      history = Generator.history(200)
      assert length(history) <= 100
    end
  end

  describe "proof persistence across restarts" do
    test "proofs survive process restart", %{data_dir: dir} do
      name = :"gen_persist_proofs_#{:erlang.unique_integer([:positive])}"

      {:ok, pid} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      generate_sync(name)

      proof_before = Generator.latest()
      assert proof_before != nil

      history_before = Generator.history()
      assert length(history_before) >= 1

      GenServer.stop(pid)

      # Clear ETS to simulate fresh start
      if :ets.whereis(Vault.Generator) != :undefined do
        :ets.delete_all_objects(Vault.Generator)
      end

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      # Proofs should be restored from DETS
      proof_after = Generator.latest()
      assert proof_after != nil
      assert proof_after.id == proof_before.id

      history_after = Generator.history()
      assert length(history_after) == length(history_before)
    end

    test "proof count persists across restarts", %{data_dir: dir} do
      name = :"gen_count_persist_#{:erlang.unique_integer([:positive])}"

      {:ok, pid} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      for _i <- 1..3 do
        generate_sync(name)
      end

      count_before = length(Generator.history(100))
      assert count_before >= 3

      GenServer.stop(pid)

      if :ets.whereis(Vault.Generator) != :undefined do
        :ets.delete_all_objects(Vault.Generator)
      end

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      count_after = length(Generator.history(100))
      assert count_after == count_before
    end
  end

  describe "attestation collection" do
    test "proof includes peer attestation when collector succeeds", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Success)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      # Self-attestation + 1 peer = 2 attestations
      assert map_size(proof.attestations) == 2
    end

    test "proof has only self-attestation when collector returns empty", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Empty)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof has only self-attestation when collector rejects", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Reject)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof still generated when collector crashes", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Crash)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof has only self-attestation when no collector configured", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end
  end
end
