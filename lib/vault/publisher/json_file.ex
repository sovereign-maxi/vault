defmodule Vault.Publisher.JSONFile do
  @moduledoc """
  Publishes reserve proofs as JSON files on disk.

  Each proof is written to `{output_dir}/proof-{timestamp}.json`.
  Useful for audit trails and local verification.
  """

  @behaviour Vault.Publisher

  @impl Vault.Publisher
  def publish(%Vault.Proof{} = proof) do
    output_dir = output_dir()

    if String.contains?(output_dir, "..") do
      {:error, :path_traversal}
    else
      do_publish(proof, output_dir)
    end
  end

  defp do_publish(proof, output_dir) do
    File.mkdir_p!(output_dir)

    timestamp = DateTime.to_unix(proof.snapshot.captured_at, :microsecond)
    filename = "proof-#{timestamp}.json"
    path = Path.join(output_dir, filename)

    data =
      Jason.encode!(
        %{
          id: Base.encode16(proof.id, case: :lower),
          status: proof.status,
          total_held_sats: proof.snapshot.total_held_sats,
          outstanding_sats: proof.snapshot.outstanding_sats,
          reserve_ratio: format_ratio(proof.snapshot.reserve_ratio),
          asset_ids: proof.snapshot.asset_ids,
          attestation_count: map_size(proof.attestations),
          metadata: safe_metadata(proof.snapshot.metadata),
          captured_at: DateTime.to_iso8601(proof.snapshot.captured_at)
        },
        pretty: true
      )

    case File.write(path, data) do
      :ok ->
        File.chmod(path, 0o600)
        {:ok, path}

      {:error, reason} ->
        {:error, {:write_failed, reason}}
    end
  end

  defp output_dir do
    Application.get_env(:vault, :json_publisher_dir, "data/proofs")
  end

  # Converts metadata values to JSON-safe types.
  # Binaries are hex-encoded, atoms become strings.
  defp safe_metadata(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} -> {to_string(k), safe_value(v)} end)
  end

  defp safe_value(v) when is_binary(v) do
    if String.printable?(v) do
      v
    else
      Base.encode16(v, case: :lower)
    end
  end

  defp safe_value(v) when is_atom(v), do: to_string(v)
  defp safe_value(v) when is_map(v), do: safe_metadata(v)
  defp safe_value(v) when is_list(v), do: Enum.map(v, &safe_value/1)
  defp safe_value(v), do: v

  defp format_ratio(:infinity), do: "infinity"
  defp format_ratio(ratio) when is_number(ratio), do: Float.round(ratio * 1.0, 6)
end
