defmodule Hyper.Node.IdPoolModelTest do
  use ExUnit.Case, async: true

  alias Hyper.Node.{Net, Users}

  @moduletag :model

  @min 50_000
  @model_max_id 1
  @world "id_pool_small::id_pool::world"
  @pools [users: {Users, {:new}, :free}, net: {Net, :claim, :release}]

  for {name, {mod, claim_msg, release_tag}} <- @pools do
    test "#{name}: every model trace replays against the real pool" do
      wire = {unquote(mod), unquote(Macro.escape(claim_msg)), unquote(release_tag)}

      for path <- traces() do
        [first | rest] = path |> File.read!() |> Jason.decode!() |> Map.fetch!("states")

        start = %{
          pool: new_pool(unquote(mod)),
          refs: %{},
          pids: %{},
          model: decode(first[@world])
        }

        finish =
          rest
          |> Enum.with_index(1)
          |> Enum.reduce(start, fn {state, index}, sim ->
            action = state["mbt::actionTaken"]
            model = decode(state[@world])
            sim = replay(action, decode(state["mbt::nondetPicks"]), sim, model, wire)

            assert abstract(sim.pool) == expected(model),
                   "#{path}: diverged from the model at step #{index} (#{action})"

            %{sim | model: model}
          end)

        Enum.each(Map.values(finish.pids), &Process.exit(&1, :kill))
      end
    end
  end

  defp replay("claimId", %{"a" => {"Some", a}}, sim, model, {mod, claim_msg, _release_tag}) do
    {:reply, reply, pool} = mod.handle_call(claim_msg, {self(), make_ref()}, sim.pool)

    case model["phase"][a] do
      {"Claimed", id} -> assert reply == {:ok, @min + id}
      {"Finished", {}} -> assert reply == {:error, :exhausted}
    end

    %{sim | pool: pool}
  end

  defp replay("releaseId", _picks, sim, _model, _wire), do: sim

  defp replay("spawnVm", %{"a" => {"Some", a}}, sim, model, _wire) do
    {"Started", %{"pid" => model_pid}} = model["phase"][a]
    %{sim | pids: Map.put(sim.pids, model_pid, parked())}
  end

  defp replay("bindOwner", %{"a" => {"Some", a}}, sim, model, {mod, _claim_msg, _release_tag}) do
    {"Started", %{"id" => id, "pid" => model_pid}} = sim.model["phase"][a]
    request = {:bind, @min + id, Map.fetch!(sim.pids, model_pid)}
    {:reply, :ok, pool} = mod.handle_call(request, {self(), make_ref()}, sim.pool)

    [real_ref] = Map.keys(pool.owners) -- Map.keys(sim.pool.owners)
    [model_ref] = Map.keys(model["pool"]["owners"]) -- Map.keys(sim.model["pool"]["owners"])

    %{sim | pool: pool, refs: Map.put(sim.refs, model_ref, real_ref)}
  end

  defp replay("vmExits", %{"pid" => {"Some", model_pid}}, sim, _model, _wire) do
    Process.exit(Map.fetch!(sim.pids, model_pid), :kill)
    sim
  end

  defp replay("vmRespawns", %{"pid" => {"Some", model_pid}}, sim, model, _wire) do
    Process.exit(Map.fetch!(sim.pids, model_pid), :kill)
    [respawned] = MapSet.to_list(MapSet.difference(model["alive"], sim.model["alive"]))
    %{sim | pids: Map.put(sim.pids, respawned, parked())}
  end

  defp replay("deliverMessage", _picks, sim, _model, {mod, _claim_msg, release_tag}) do
    {:noreply, pool} =
      case hd(sim.model["pool"]["mailbox"]) do
        {"Free", id} ->
          mod.handle_cast({release_tag, @min + id}, sim.pool)

        {"Down", model_ref} ->
          real_ref = Map.fetch!(sim.refs, model_ref)
          down = assert_receive {:DOWN, ^real_ref, :process, _owner, _reason}
          mod.handle_info(down, sim.pool)
      end

    %{sim | pool: pool}
  end

  defp parked, do: spawn(fn -> Process.sleep(:infinity) end)

  defp abstract(pool) do
    %{
      bump: pool.next - @min,
      freed: pool.freed |> :queue.to_list() |> Enum.map(&(&1 - @min)),
      owned: pool.owners |> Map.values() |> Enum.map(&(&1 - @min)) |> Enum.sort()
    }
  end

  defp expected(model) do
    %{
      bump: model["pool"]["bump"],
      freed: model["pool"]["freed"],
      owned: model["pool"]["owners"] |> Map.values() |> Enum.sort()
    }
  end

  defp new_pool(Users), do: %Users.State{max: @min + @model_max_id, next: @min}

  defp new_pool(Net),
    do: %Net.State{host: :unused_by_the_id_pool, max: @min + @model_max_id, next: @min}

  defp traces do
    dir =
      System.get_env("HYPER_MODEL_TRACES") ||
        flunk("HYPER_MODEL_TRACES is unset: run spec/traces.sh <dir> and point it there")

    case Path.wildcard(Path.join(dir, "id_pool_*.itf.json")) do
      [] -> flunk("no id_pool traces in #{dir}: run spec/traces.sh #{dir}")
      paths -> paths
    end
  end

  defp decode(%{"#bigint" => digits}), do: String.to_integer(digits)
  defp decode(%{"#map" => pairs}), do: Map.new(pairs, fn [k, v] -> {decode(k), decode(v)} end)
  defp decode(%{"#set" => items}), do: MapSet.new(items, &decode/1)
  defp decode(%{"#tup" => items}), do: items |> Enum.map(&decode/1) |> List.to_tuple()
  defp decode(%{"tag" => tag, "value" => value}), do: {tag, decode(value)}
  defp decode(%{} = record), do: Map.new(record, fn {k, v} -> {k, decode(v)} end)
  defp decode(items) when is_list(items), do: Enum.map(items, &decode/1)
  defp decode(scalar), do: scalar
end
