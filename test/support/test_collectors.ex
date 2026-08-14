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

defmodule Vault.TestCollector.FixedKey do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  # Fixed Ed25519 key so tests can register the guardian's pubkey.
  @priv <<1::256>>

  @spec pubkey() :: binary()
  def pubkey, do: elem(:crypto.generate_key(:eddsa, :ed25519, @priv), 0)

  @spec guardian_id() :: binary()
  def guardian_id, do: binary_part(:crypto.hash(:sha256, pubkey()), 0, 16)

  @impl Vault.AttestationCollector
  def collect(snapshot) do
    {:ok, [Vault.Attestation.create({guardian_id(), @priv}, snapshot)]}
  end
end

defmodule Vault.TestCollector.Forged do
  @moduledoc false
  @behaviour Vault.AttestationCollector

  @impl Vault.AttestationCollector
  def collect(snapshot) do
    # Claims FixedKey's guardian_id but signs with a different key —
    # verification against the registered pubkey must fail.
    {priv, _pub} = :crypto.generate_key(:eddsa, :ed25519)
    att = Vault.Attestation.create({Vault.TestCollector.FixedKey.guardian_id(), priv}, snapshot)
    {:ok, [att]}
  end
end
