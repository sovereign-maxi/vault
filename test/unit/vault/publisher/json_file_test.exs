defmodule Vault.Publisher.JSONFileTest do
  use ExUnit.Case, async: false

  alias Vault.{Proof, Snapshot}
  alias Vault.Publisher.JSONFile

  setup do
    dir = Path.join(System.tmp_dir!(), "vault_json_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    Application.put_env(:vault, :json_publisher_dir, dir)

    on_exit(fn ->
      Application.delete_env(:vault, :json_publisher_dir)
      File.rm_rf!(dir)
    end)

    snapshot =
      Snapshot.from_values(
        total_held_sats: 100_000,
        outstanding_sats: 50_000,
        asset_ids: ["ks-1"],
        metadata: %{epoch_id: 7}
      )

    signing_proof =
      snapshot
      |> Proof.new()
      |> Proof.transition(:signing)
      |> elem(1)

    {:ok, proof: signing_proof, dir: dir}
  end

  test "publishes proof as JSON file", %{proof: proof, dir: dir} do
    assert {:ok, path} = JSONFile.publish(proof)
    assert String.starts_with?(path, dir)
    assert String.ends_with?(path, ".json")
    assert File.exists?(path)
  end

  test "JSON content is valid and contains expected fields", %{proof: proof} do
    {:ok, path} = JSONFile.publish(proof)
    {:ok, content} = File.read(path)
    {:ok, decoded} = Jason.decode(content)

    assert decoded["total_held_sats"] == 100_000
    assert decoded["outstanding_sats"] == 50_000
    assert decoded["reserve_ratio"] == 2.0
    assert decoded["asset_ids"] == ["ks-1"]
    assert decoded["attestation_count"] == 0
    assert is_binary(decoded["captured_at"])
    assert is_binary(decoded["id"])
  end

  test "multiple proofs create separate files", %{proof: proof, dir: dir} do
    {:ok, _path1} = JSONFile.publish(proof)

    snap2 = Snapshot.from_values(total_held_sats: 200_000, outstanding_sats: 100_000)
    {:ok, signing_proof2} = snap2 |> Proof.new() |> Proof.transition(:signing)
    {:ok, _path2} = JSONFile.publish(signing_proof2)

    files = File.ls!(dir)
    assert length(files) >= 2
  end
end
