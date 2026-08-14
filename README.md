# Vault

Reserve proof generation and attestation for custodial services.

Periodically captures reserve snapshots, signs attestations, evaluates solvency, and publishes proofs to configured channels. Products implement `Vault.Source` to provide reserve and liability data. Vault handles the rest.

Source: [github.com/sovereign-maxi/vault](https://github.com/sovereign-maxi/vault)

## Installation

Add `vault` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:vault, path: "../vault"}
  ]
end
```

## Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                              vault                              │
│                                                                 │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────────┐   │
│  │   Snapshot   │  │ Attestation  │  │       Proof          │   │
│  │(point-in-time│  │  (Ed25519)   │  │   (lifecycle)        │   │
│  └──────────────┘  └──────────────┘  └──────────────────────┘   │
│                                                                 │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────────┐   │
│  │  Generator   │  │   Detector   │  │     Publisher        │   │
│  │   (timer)    │  │ (thresholds) │  │    (behaviour)       │   │
│  └──────────────┘  └──────────────┘  └──────────────────────┘   │
│                                                                 │
│  Behaviours (product app implements):                           │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────────┐   │
│  │    Source    │  │  Publisher   │  │ AttestationCollector │   │
│  │  (reserves)  │  │  (channel)   │  │   (federation)       │   │
│  └──────────────┘  └──────────────┘  └──────────────────────┘   │
└─────────────────────────────────────────────────────────────────┘
```

## Modules

| Module | Purpose |
|--------|---------|
| `Vault.Source` | Behaviour for products to provide reserve and liability data |
| `Vault.Snapshot` | Point-in-time capture of reserve state |
| `Vault.Attestation` | Ed25519-signed attestation of snapshot correctness |
| `Vault.Proof` | Reserve proof with lifecycle state machine |
| `Vault.Detector` | Graduated reserve ratio evaluation (healthy/warning/deficit/critical) |
| `Vault.Generator` | Timer-driven proof generation GenServer with DETS persistence |
| `Vault.AttestationCollector` | Behaviour for collecting attestations from federation peers |
| `Vault.Publisher` | Behaviour for proof publishing channels |
| `Vault.Publisher.JSONFile` | Publishes proofs as JSON files on disk |

## Usage

### Source Behaviour

Products implement `Vault.Source` to provide data:

```elixir
defmodule MyApp.VaultSource do
  @behaviour Vault.Source

  @impl Vault.Source
  def reserves do
    %{total_held: MyApp.Lightning.balance()}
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
    %{epoch_id: 42, state_root: <<0::256>>}
  end
end
```

### Generator

Start the proof generator in your supervision tree:

```elixir
children = [
  {Vault.Generator,
   source: MyApp.VaultSource,
   publishers: [MyApp.NostrPublisher, Vault.Publisher.JSONFile],
   attestation_collector: MyApp.ProofCollector,  # optional, for federation
   interval_ms: 600_000,
   data_dir: "/data"}
]
```

Query state:

```elixir
alias Vault.Generator

Generator.latest()          # Most recent proof
Generator.status()          # :healthy | :warning | :deficit | :critical_deficit
Generator.history(10)       # Last 10 proofs
Generator.generate_now()    # Trigger immediate cycle
```

### Snapshots

```elixir
alias Vault.Snapshot

# Capture from a source module
snap = Snapshot.capture(MyApp.VaultSource)
snap.total_held      # 100_000
snap.outstanding     # 30_000
snap.reserve_ratio        # 3.333...

# Query solvency
Snapshot.solvent?(snap)     # true
Snapshot.deficit(snap) # 0
Snapshot.surplus(snap) # 70_000
```

### Attestations

```elixir
alias Vault.Attestation

# Create a signed attestation
att = Attestation.create({guardian_id, private_key}, snapshot)

# Verify signature
{:ok, att} = Attestation.verify(att, public_key)

# Deterministic canonical bytes for signing
bytes = Attestation.canonical_bytes(att)
```

### Proofs

```elixir
alias Vault.Proof

# Lifecycle: assembling -> signing -> published | failed
proof = Proof.new(snapshot)
proof = Proof.add_attestation(proof, attestation)
{:ok, proof} = Proof.transition(proof, :signing)
{:ok, proof} = Proof.transition(proof, :published)

# Check attestation threshold
Proof.sufficient_attestations?(proof, 2) # true if >= 2 attestations

# Deterministic bytes for threshold signing
bytes = Proof.canonical_bytes(proof) # 32-byte SHA256
```

### Deficit Detection

```elixir
alias Vault.Detector

# Evaluate a snapshot
Detector.evaluate(snapshot) # :healthy | :warning | :deficit | :critical_deficit

# Detect transitions
{status, transition} = Detector.evaluate_transition(snapshot, previous_status)
# transition: :unchanged | :degraded | :recovered

Detector.problematic?(:deficit) # true
```

### Publisher Behaviour

Implement custom publishing channels:

```elixir
defmodule MyApp.NostrPublisher do
  @behaviour Vault.Publisher

  @impl Vault.Publisher
  def publish(proof) do
    event = build_nostr_event(proof)
    {:ok, event.id}
  end
end
```

## Architecture

* **Source behaviour**: products define where the data comes from; Vault handles the rest
* **Publisher behaviour**: pluggable output channels (Nostr, files, APIs, etc.)
* **Ed25519 attestations**: each guardian independently signs snapshots
* **Federation attestation**: optional `AttestationCollector` behaviour for multi-guardian proof verification
* **DETS persistence**: proof history survives process restarts
* **Graduated detection**: healthy/warning/deficit/critical with transition tracking
* **Timer-driven**: configurable interval, on-demand generation
* **Deterministic serialization**: canonical big-endian u64 encoding for cross-architecture verification
* **Unit-agnostic**: amounts are integers in the host application's atomic unit (satoshis, piconero, etc.); Vault never interprets the unit

## Development

### Pre-commit Hook

```bash
git config core.hooksPath hooks
```

### Testing

```bash
# Run all tests
mix test

# Unit tests (pure functions)
mix test test/unit/

# Integration tests (stateful GenServers)
mix test test/integration/

# Check code style
mix credo --strict

# Type checking
mix dialyzer
```

## Dependencies

```elixir
defp deps do
  [
    {:jason, "~> 1.4"}
  ]
end
```

## License

MIT. See [LICENSE](LICENSE).
