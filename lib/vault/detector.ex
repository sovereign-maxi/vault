defmodule Vault.Detector do
  @moduledoc """
  Evaluates reserve ratio from snapshots and returns graduated status.

  Thresholds:

  * `:healthy`: ratio >= 1.01
  * `:warning`: ratio >= 1.0 and < 1.01
  * `:deficit`: ratio >= 0.95 and < 1.0
  * `:critical_deficit`: ratio < 0.95
  """

  alias Vault.Snapshot

  @type status :: :healthy | :warning | :deficit | :critical_deficit

  @default_healthy_threshold 1.01
  @default_warning_threshold 1.0
  @default_critical_threshold 0.95

  @doc """
  Evaluates a snapshot and returns the reserve status.

  Classification is done with integer cross-multiplication on
  `total_held`/`outstanding` — the float `reserve_ratio` is display-only
  and never used for status decisions (float rounding at very large
  magnitudes could flip a boundary classification).

  Accepts optional thresholds:

  * `:healthy`: ratio above which status is healthy (default: 1.01)
  * `:warning`: ratio above which status is warning (default: 1.0)
  * `:critical`: ratio below which status is critical (default: 0.95)
  """
  @spec evaluate(Snapshot.t(), keyword()) :: status()
  def evaluate(snapshot, opts \\ [])

  def evaluate(%Snapshot{outstanding: 0}, _opts), do: :healthy
  def evaluate(%Snapshot{reserve_ratio: :infinity}, _opts), do: :healthy

  def evaluate(%Snapshot{} = snapshot, opts) do
    healthy = Keyword.get(opts, :healthy, @default_healthy_threshold)
    warning = Keyword.get(opts, :warning, @default_warning_threshold)
    critical = Keyword.get(opts, :critical, @default_critical_threshold)

    held = snapshot.total_held
    outstanding = snapshot.outstanding

    cond do
      ratio_at_least?(held, outstanding, healthy) -> :healthy
      ratio_at_least?(held, outstanding, warning) -> :warning
      ratio_at_least?(held, outstanding, critical) -> :deficit
      true -> :critical_deficit
    end
  end

  # held/outstanding >= threshold, without floats:
  # held * 10_000 >= outstanding * round(threshold * 10_000)
  defp ratio_at_least?(held, outstanding, threshold) do
    held * 10_000 >= outstanding * round(threshold * 10_000)
  end

  @doc """
  Evaluates a snapshot and detects status transitions.

  Returns `{current_status, transition}` where transition is
  `:unchanged`, `:degraded`, or `:recovered`.
  """
  @spec evaluate_transition(Snapshot.t(), status(), keyword()) ::
          {status(), :unchanged | :degraded | :recovered}
  def evaluate_transition(snapshot, previous_status, opts \\ [])

  def evaluate_transition(%Snapshot{} = snapshot, previous_status, opts) do
    current = evaluate(snapshot, opts)

    transition =
      cond do
        current == previous_status -> :unchanged
        severity(current) > severity(previous_status) -> :degraded
        true -> :recovered
      end

    {current, transition}
  end

  @doc "Returns true if the status indicates a reserve problem."
  @spec problematic?(status()) :: boolean()
  def problematic?(:healthy), do: false
  def problematic?(:warning), do: false
  def problematic?(:deficit), do: true
  def problematic?(:critical_deficit), do: true

  # --- Private ---

  defp severity(:healthy), do: 0
  defp severity(:warning), do: 1
  defp severity(:deficit), do: 2
  defp severity(:critical_deficit), do: 3
end
