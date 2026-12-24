defmodule Hyper.Node.Reaper.ReapTest do
  use ExUnit.Case, async: false

  alias Hyper.Node.Reaper
  alias Hyper.Test.SuidHelperStub

  @moduletag :capture_log
  @moduletag :tmp_dir

  test "reaping an orphan deletes its thin id, not only its device", %{tmp_dir: tmp} do
    requests = Path.join(tmp, "requests")
    SuidHelperStub.install!(tmp, ~s(echo "$1" >> #{requests}; echo '{"result":"destroyed"}'))

    assert Reaper.reap("v1") == :ok

    sent = requests |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"op" => "thin_destroy", "pool" => "hyper-thinpool", "name" => "hyper-rw-v1"} in sent
  end
end
