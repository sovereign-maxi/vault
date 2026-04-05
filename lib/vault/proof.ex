defmodule Vault.Proof do
  @moduledoc """
  Assembled reserve proof with attestations, threshold signature, and lifecycle.

  Lifecycle: `:assembling` -> `:signing` -> `:published` | `:failed`

  Canonical serialization uses big-endian u64 encoding for deterministic
  byte output that can be verified across architectures.
  """

  alias Vault.{Attestation, Snapshot}

  @enforce_keys [:id, :snapshot, :status]

  defstruct [
    :id,
    :snapshot,
    :threshold_signature,
    attestations: %{},
    status: :assembling,
    published_at: nil,
    publish_ref: nil
  ]

  @type status :: :assembling | :signing | :published | :failed

  @type t :: %__MODULE__{
          id: binary(),
          snapshot: Snapshot.t(),
          attestations: %{binary() => Attestation.t()},
          threshold_signature: binary() | nil,
          status: status(),
          published_at: DateTime.t() | nil,
          publish_ref: term()
        }

  @doc "Creates a new proof from a snapshot in `:assembling` status."
  @spec new(Snapshot.t()) :: t()
  def new(%Snapshot{} = snapshot) do
    %__MODULE__{
      id: snapshot.id,
      snapshot: snapshot,
      attestations: %{},
      status: :assembling
    }
  end

  @doc """
  Adds a guardian attestation. Deduplicates by guardian_id.

  Raises if the attestation's snapshot_id doesn't match the proof's snapshot,
  or if the proof is not in `:assembling` status.
  """
  @spec add_attestation(t(), Attestation.t()) :: t()
  def add_attestation(%__MODULE__{status: :assembling} = proof, %Attestation{} = att) do
    unless att.snapshot_id == proof.snapshot.id do
      raise ArgumentError,
            "attestation snapshot_id mismatch: expected #{inspect(proof.snapshot.id)}, " <>
              "got #{inspect(att.snapshot_id)}"
    end

    %{proof | attestations: Map.put(proof.attestations, att.guardian_id, att)}
  end

  def add_attestation(%__MODULE__{status: status}, %Attestation{}) do
    raise ArgumentError, "cannot add attestation to proof in #{status} status"
  end

  @doc """
  Checks if enough attestations have been collected.

  Note: this only checks the count, not signature validity.
  Use `Vault.Attestation.verify/2` to verify individual signatures.
  """
  @spec sufficient_attestations?(t(), pos_integer()) :: boolean()
  def sufficient_attestations?(%__MODULE__{attestations: atts}, threshold) do
    map_size(atts) >= threshold
  end

  @doc "Transitions the proof to a new status."
  @spec transition(t(), status()) :: {:ok, t()} | {:error, :invalid_transition}
  def transition(%__MODULE__{status: :assembling} = proof, :signing) do
    {:ok, %{proof | status: :signing}}
  end

  def transition(%__MODULE__{status: :signing} = proof, :published) do
    {:ok, %{proof | status: :published, published_at: DateTime.utc_now()}}
  end

  def transition(%__MODULE__{status: :signing} = proof, :failed) do
    {:ok, %{proof | status: :failed}}
  end

  def transition(%__MODULE__{status: :assembling} = proof, :failed) do
    {:ok, %{proof | status: :failed}}
  end

  def transition(%__MODULE__{status: :published} = proof, :failed) do
    {:ok, %{proof | status: :failed}}
  end

  def transition(_proof, _status), do: {:error, :invalid_transition}

  @doc "Returns true if the proof has been published."
  @spec published?(t()) :: boolean()
  def published?(%__MODULE__{status: :published}), do: true
  def published?(_proof), do: false

  @doc """
  Produces deterministic canonical bytes for threshold signing.

  SHA256(total_held || outstanding || timestamp || metadata_hash)
  All integers encoded as unsigned big-endian 64-bit.
  """
  @spec canonical_bytes(t()) :: binary()
  def canonical_bytes(%__MODULE__{snapshot: snap}) do
    timestamp = DateTime.to_unix(snap.captured_at)

    # Use sorted JSON for metadata hash — deterministic across OTP
    # versions and map key ordering (unlike :erlang.term_to_binary).
    string_keyed =
      snap.metadata
      |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
      |> Enum.into(%{}, fn {k, v} -> {to_string(k), v} end)

    metadata_hash = :crypto.hash(:sha256, Jason.encode!(string_keyed))

    payload =
      "vault:proof:v1:" <>
        <<snap.total_held_sats::unsigned-big-integer-size(64)>> <>
        <<snap.outstanding_sats::unsigned-big-integer-size(64)>> <>
        <<timestamp::unsigned-big-integer-size(64)>> <>
        metadata_hash

    :crypto.hash(:sha256, payload)
  end
end
