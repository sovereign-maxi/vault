defmodule Vault.TestCollector.Success do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  @impl Vault.AttestationCollector
  def collect(snapshot) do
    # Simulate a peer attestation using a different key.
    {priv, pub} = :crypto.generate_key(:eddsa, :ed25519)
    guardian_id = binary_part(:crypto.hash(:sha256, pub), 0, 16)
    attestation = Vault.Attestation.create({guardian_id, priv}, snapshot)
    {:ok, [attestation]}
  end
end

defmodule Vault.TestCollector.Reject do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  @impl Vault.AttestationCollector
  def collect(_snapshot) do
    {:error, :snapshot_mismatch}
  end
end

defmodule Vault.TestCollector.Empty do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  @impl Vault.AttestationCollector
  def collect(_snapshot) do
    {:ok, []}
  end
end

defmodule Vault.TestCollector.Crash do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  @impl Vault.AttestationCollector
  def collect(_snapshot) do
    raise "boom"
  end
end
