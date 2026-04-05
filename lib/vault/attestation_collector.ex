defmodule Vault.AttestationCollector do
  @moduledoc """
  Behaviour for collecting attestations from federation peers.

  Products implement this to integrate reserve proof verification
  with their federation layer. The collector broadcasts the leader's
  snapshot to peers, each peer independently verifies and attests,
  and the collector returns the gathered attestations.

  If a peer's snapshot disagrees with the leader's, it should reject
  rather than attest — disagreement is a critical signal.

  ## Example

      defmodule MyApp.ProofCollector do
        @behaviour Vault.AttestationCollector

        @impl true
        def collect(snapshot) do
          case MyApp.Federation.request_attestations(snapshot) do
            {:ok, attestations} -> {:ok, attestations}
            {:error, reason} -> {:error, reason}
          end
        end
      end
  """

  alias Vault.{Attestation, Snapshot}

  @doc """
  Collect attestations from federation peers for the given snapshot.

  Returns `{:ok, [Attestation.t()]}` with peer attestations, or
  `{:error, reason}` if collection fails. An empty list is valid
  (no peers responded, proof continues with self-attestation only).
  """
  @callback collect(Snapshot.t()) :: {:ok, [Attestation.t()]} | {:error, term()}
end
