defmodule Vault.Source do
  @moduledoc """
  Behaviour for products to provide reserve and liability data.

  Products implement this to feed Vault with the data it needs to
  generate reserve proofs. Vault calls these during each proof cycle.

  Vault is unit-agnostic: all amounts are reported in whatever
  atomic unit the host application uses (satoshis, piconero, etc.).
  Vault never interprets the unit; it just sums, compares, and
  serializes.

  ## Example

      defmodule MyApp.VaultSource do
        @behaviour Vault.Source

        @impl Vault.Source
        def reserves do
          balance = MyApp.Lightning.balance()
          %{total_held: balance}
        end

        @impl Vault.Source
        def liabilities do
          %{issued: 50_000, redeemed: 20_000, outstanding: 30_000}
        end

        @impl Vault.Source
        def asset_ids do
          ["keyset-abc123", "keyset-def456"]
        end

        @impl Vault.Source
        def metadata do
          %{epoch_id: 42, state_root: <<0::256>>, spent_count: 1234}
        end
      end
  """

  @doc "Returns the total reserves held. Must include `:total_held`. May include additional keys."
  @callback reserves() :: map()

  @doc """
  Returns current liability state.

  Must include `:issued`, `:redeemed`, and `:outstanding`. All values
  are non-negative integers in the host's atomic unit.
  """
  @callback liabilities() :: %{
              issued: non_neg_integer(),
              redeemed: non_neg_integer(),
              outstanding: non_neg_integer()
            }

  @doc "Returns active asset identifiers (keyset IDs, deposit addresses, etc.)."
  @callback asset_ids() :: [String.t()]

  @doc """
  Returns product-specific metadata to include in snapshots.

  Common fields: `epoch_id`, `state_root`, `spent_count`.
  All fields are optional; return `%{}` if none apply.
  """
  @callback metadata() :: map()
end
