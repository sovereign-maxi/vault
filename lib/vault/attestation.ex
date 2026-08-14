defmodule Vault.Attestation do
  @moduledoc """
  Guardian-signed attestation of a reserve snapshot's correctness.

  Each guardian independently verifies snapshot data and signs with
  their Ed25519 key. Uses canonical byte encoding for deterministic
  signature payloads.
  """

  alias Vault.Snapshot

  @enforce_keys [
    :guardian_id,
    :snapshot_id,
    :total_held,
    :outstanding,
    :signature,
    :created_at
  ]

  defstruct [
    :guardian_id,
    :snapshot_id,
    :total_held,
    :outstanding,
    :signature,
    :created_at
  ]

  @type t :: %__MODULE__{
          guardian_id: binary(),
          snapshot_id: binary(),
          total_held: non_neg_integer(),
          outstanding: non_neg_integer(),
          signature: binary(),
          created_at: DateTime.t()
        }

  @doc """
  Creates a signed attestation from a guardian key pair and snapshot.

  The `guardian_key` is `{guardian_id, private_key}` where `private_key`
  is a 32-byte Ed25519 signing key.
  """
  @spec create({binary(), binary()}, Snapshot.t()) :: t()
  def create({guardian_id, private_key}, %Snapshot{} = snapshot) do
    now = DateTime.utc_now()

    attestation = %__MODULE__{
      guardian_id: guardian_id,
      snapshot_id: snapshot.id,
      total_held: snapshot.total_held,
      outstanding: snapshot.outstanding,
      signature: <<>>,
      created_at: now
    }

    payload = canonical_bytes(attestation)
    signature = :crypto.sign(:eddsa, :none, payload, [private_key, :ed25519])

    %{attestation | signature: signature}
  end

  @doc "Verifies the Ed25519 signature of an attestation against a public key."
  @spec verify(t(), binary()) :: {:ok, t()} | {:error, :invalid_signature}
  def verify(%__MODULE__{} = attestation, public_key) do
    payload = canonical_bytes(attestation)

    if :crypto.verify(:eddsa, :none, payload, attestation.signature, [public_key, :ed25519]) do
      {:ok, attestation}
    else
      {:error, :invalid_signature}
    end
  end

  @doc "Checks if attestation's snapshot ID matches the snapshot."
  @spec matches_snapshot?(t(), Snapshot.t()) :: boolean()
  def matches_snapshot?(%__MODULE__{} = att, %Snapshot{} = snap) do
    att.snapshot_id == snap.id
  end

  @doc """
  Produces the deterministic byte payload for signing.

  Format: domain_tag ++ version ++ guardian_id ++ snapshot_id ++
          total_held(u64be) ++ outstanding(u64be) ++ timestamp(u64be)

  Includes domain separation (`"vault:att:v1"`) to prevent cross-protocol
  signature replay, and timestamp to prevent replay across snapshots.

  The concatenation is unframed, so `guardian_id` and `snapshot_id`
  MUST be fixed-length byte strings (16 and 32 bytes respectively, as
  produced by `Vault.Generator`'s key handling). A variable-length id
  would allow two different (guardian, snapshot) pairs to collide into
  one payload.
  """
  @spec canonical_bytes(t()) :: binary()
  def canonical_bytes(%__MODULE__{} = att) do
    timestamp = DateTime.to_unix(att.created_at)

    "vault:att:v1:" <>
      att.guardian_id <>
      att.snapshot_id <>
      <<att.total_held::unsigned-big-integer-size(64)>> <>
      <<att.outstanding::unsigned-big-integer-size(64)>> <>
      <<timestamp::unsigned-big-integer-size(64)>>
  end
end
