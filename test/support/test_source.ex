defmodule Vault.TestSource do
  @moduledoc false
  @behaviour Vault.Source

  @impl Vault.Source
  def reserves, do: %{total_sats: 100_000}

  @impl Vault.Source
  def liabilities, do: %{issued: 80_000, redeemed: 30_000, outstanding: 50_000}

  @impl Vault.Source
  def asset_ids, do: ["keyset-abc", "keyset-def"]

  @impl Vault.Source
  def metadata, do: %{epoch_id: 1, state_root: <<0::256>>, spent_count: 42}
end

defmodule Vault.EmptySource do
  @moduledoc false
  @behaviour Vault.Source

  @impl Vault.Source
  def reserves, do: %{total_sats: 0}

  @impl Vault.Source
  def liabilities, do: %{issued: 0, redeemed: 0, outstanding: 0}

  @impl Vault.Source
  def asset_ids, do: []

  @impl Vault.Source
  def metadata, do: %{}
end

defmodule Vault.DeficitSource do
  @moduledoc false
  @behaviour Vault.Source

  @impl Vault.Source
  def reserves, do: %{total_sats: 40_000}

  @impl Vault.Source
  def liabilities, do: %{issued: 100_000, redeemed: 50_000, outstanding: 50_000}

  @impl Vault.Source
  def asset_ids, do: ["keyset-abc"]

  @impl Vault.Source
  def metadata, do: %{epoch_id: 5}
end
