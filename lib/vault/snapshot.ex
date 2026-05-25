defmodule Vault.Snapshot do
  @moduledoc """
  Point-in-time capture of reserve state.

  Collects data from a `Vault.Source` implementation to produce an
  immutable snapshot of reserves, liabilities, and reserve ratio.
  All amounts are in the host application's atomic unit.
  """

  @enforce_keys [
    :id,
    :total_held,
    :total_issued,
    :total_redeemed,
    :outstanding,
    :reserve_ratio,
    :asset_ids,
    :captured_at
  ]

  defstruct [
    :id,
    :total_held,
    :total_issued,
    :total_redeemed,
    :outstanding,
    :reserve_ratio,
    :asset_ids,
    :captured_at,
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          id: binary(),
          total_held: non_neg_integer(),
          total_issued: non_neg_integer(),
          total_redeemed: non_neg_integer(),
          outstanding: non_neg_integer(),
          reserve_ratio: float() | :infinity,
          asset_ids: [String.t()],
          metadata: map(),
          captured_at: DateTime.t()
        }

  @doc """
  Captures a snapshot from a `Vault.Source` implementation.
  """
  @capture_timeout_ms 10_000

  @spec capture(module()) :: t()
  def capture(source_module) do
    now = DateTime.utc_now()

    # Each Source callback gets a 10s timeout to prevent a hanging
    # external call from blocking the Generator indefinitely.
    reserves = call_with_timeout(fn -> source_module.reserves() end, :reserves)
    liabilities = call_with_timeout(fn -> source_module.liabilities() end, :liabilities)
    asset_ids = call_with_timeout(fn -> source_module.asset_ids() end, :asset_ids)
    metadata = call_with_timeout(fn -> source_module.metadata() end, :metadata)

    total_held = reserves.total_held
    outstanding = liabilities.outstanding

    validate_non_negative!(:total_held, total_held)
    validate_non_negative!(:issued, liabilities.issued)
    validate_non_negative!(:redeemed, liabilities.redeemed)
    validate_non_negative!(:outstanding, outstanding)

    ratio = compute_ratio(total_held, outstanding)

    %__MODULE__{
      id: derive_id(metadata, now),
      total_held: total_held,
      total_issued: liabilities.issued,
      total_redeemed: liabilities.redeemed,
      outstanding: outstanding,
      reserve_ratio: ratio,
      asset_ids: asset_ids,
      metadata: metadata,
      captured_at: now
    }
  end

  @doc "Captures a snapshot from explicit values."
  @spec from_values(keyword()) :: t()
  def from_values(opts) do
    now = Keyword.get(opts, :captured_at, DateTime.utc_now())
    held = Keyword.fetch!(opts, :total_held)
    issued = Keyword.get(opts, :total_issued, 0)
    redeemed = Keyword.get(opts, :total_redeemed, 0)
    outstanding = Keyword.get(opts, :outstanding, held)
    metadata = Keyword.get(opts, :metadata, %{})

    validate_non_negative!(:total_held, held)
    validate_non_negative!(:total_issued, issued)
    validate_non_negative!(:total_redeemed, redeemed)
    validate_non_negative!(:outstanding, outstanding)

    %__MODULE__{
      id: derive_id(metadata, now),
      total_held: held,
      total_issued: issued,
      total_redeemed: redeemed,
      outstanding: outstanding,
      reserve_ratio: compute_ratio(held, outstanding),
      asset_ids: Keyword.get(opts, :asset_ids, []),
      metadata: metadata,
      captured_at: now
    }
  end

  @doc "Returns true if reserves cover all outstanding liabilities."
  @spec solvent?(t()) :: boolean()
  def solvent?(%__MODULE__{total_held: held, outstanding: outstanding}) do
    held >= outstanding
  end

  @doc "Returns the deficit (0 if solvent)."
  @spec deficit(t()) :: non_neg_integer()
  def deficit(%__MODULE__{total_held: held, outstanding: outstanding}) do
    if outstanding > held, do: outstanding - held, else: 0
  end

  @doc "Returns the surplus (0 if in deficit)."
  @spec surplus(t()) :: non_neg_integer()
  def surplus(%__MODULE__{total_held: held, outstanding: outstanding}) do
    if held > outstanding, do: held - outstanding, else: 0
  end

  # --- Private ---

  # Float division is intentional here: the ratio is used for graduated
  # status evaluation (Detector) and display, not for financial arithmetic.
  # Solvency checks use integer comparison (held >= outstanding).
  defp compute_ratio(_held, 0), do: :infinity
  defp compute_ratio(held, outstanding), do: held / outstanding

  defp call_with_timeout(fun, callback_name) do
    task = Task.async(fun)

    case Task.yield(task, @capture_timeout_ms) || Task.shutdown(task) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        raise RuntimeError,
              "Snapshot: #{callback_name} callback crashed: #{inspect(reason)}"

      nil ->
        raise RuntimeError,
              "Snapshot: #{callback_name} callback timed out after #{@capture_timeout_ms}ms"
    end
  end

  defp validate_non_negative!(_field, value) when is_integer(value) and value >= 0, do: :ok

  defp validate_non_negative!(field, value) do
    raise ArgumentError,
          "Snapshot: #{field} must be a non-negative integer, got: #{inspect(value)}"
  end

  defp derive_id(metadata, timestamp) do
    epoch_id = Map.get(metadata, :epoch_id, 0)
    ts = DateTime.to_unix(timestamp, :microsecond)

    # Use fixed-width binary encoding; deterministic across OTP versions.
    input = "vault:#{epoch_id}:#{ts}"
    :crypto.hash(:sha256, input)
  end
end
