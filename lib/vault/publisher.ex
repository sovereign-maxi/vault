defmodule Vault.Publisher do
  @moduledoc """
  Behaviour for proof publishing channels.

  Products implement publishers to send reserve proofs to external
  systems (Nostr relays, APIs, files, etc.).

  ## Example

      defmodule MyApp.NostrPublisher do
        @behaviour Vault.Publisher

        @impl Vault.Publisher
        def publish(proof) do
          event = build_nostr_event(proof)
          {:ok, event.id}
        end
      end
  """

  @doc """
  Publishes a reserve proof.

  Returns `{:ok, reference}` on success where reference is a
  publisher-specific identifier (event ID, URL, file path, etc.),
  or `{:error, reason}` on failure.
  """
  @callback publish(Vault.Proof.t()) :: {:ok, term()} | {:error, term()}
end
