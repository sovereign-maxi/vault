defmodule Vault do
  @moduledoc """
  Reserve proof generation and attestation for custodial services.

  Vault periodically captures reserve snapshots, signs attestations,
  evaluates solvency, and publishes proofs to configured channels.

  Products implement `Vault.Source` to provide reserve and liability
  data. Vault handles the rest — attestation, signing, deficit
  detection, and publishing.

  ## Components

  - `Vault.Source` — behaviour for products to provide data
  - `Vault.Snapshot` — point-in-time reserve state capture
  - `Vault.Attestation` — Ed25519-signed attestation of snapshots
  - `Vault.Proof` — assembled proof with lifecycle state machine
  - `Vault.Detector` — graduated reserve ratio evaluation
  - `Vault.Generator` — timer-driven proof generation GenServer
  - `Vault.Publisher` — behaviour for proof publishing channels
  """
end
