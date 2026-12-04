defmodule Hyper.Node.IdPoolModelTest do
  use ExUnit.Case, async: true

  alias Hyper.Node.{Net, Users}

  @moduletag :model

  @min 50_000
  @model_max_id 3
  @world "id_pool_replay::id_pool::world"
  @down_timeout_ms 5_000
  @pools [users: {Users, {:new}, :free}, net: {Net, :claim, :release}]
  @model_actions ~w(claimId releaseId spawnVm bindOwner vmExits vmRespawns deliverMessage)

  for {name, {mod, claim_msg, release_tag}} <- @pools do
    test "#{name}: every model trace replays against the real pool" do
      wire = {unquote(mod), unquote(Macro.escape(claim_msg)), unquote(release_tag)}
      replayed = traces() |> Enum.flat_map(&replay_trace(&1, wire)) |> MapSet.new()
      assert replayed == MapSet.new(@model_actions)
    end
  end

  defp replay_trace(path, {mod, _claim_msg, _release_tag} = wire) do
    [first | rest] = path |> File.read!() |> Jason.decode!() |> Map.fetch!("states")
    start = %{pool: new_pool(mod), refs: %{}, pids: %{}, pre: world(first)}

    finish =
      rest
      |> Enum.with_index(1)
      |> Enum.reduce(start, fn {state, index}, sim ->
        action = state["mbt::actionTaken"]

        located("#{path}: step #{index} (#{action})", fn ->
          advance(sim, action, state, wire)
        end)
      end)

    Enum.each(Map.values(finish.pids), &Process.exit(&1, :kill))
    Enum.map(rest, & &1["mbt::actionTaken"])
  end

  defp advance(sim, action, state, wire) do
    post = world(state)
    sim = replay(action, decode(state["mbt::nondetPicks"]), sim, post, wire)
    assert abstract(sim.pool) == expected(post)
    %{sim | pre: post}
  end

  defp located(place, fun) do
    fun.()
  rescue
    error in ExUnit.AssertionError ->
      reraise %{error | message: "#{place}: #{error.message}"}, __STACKTRACE__

    error ->
      reraise "#{place}: #{Exception.message(error)}", __STACKTRACE__
  end

  defp replay("claimId", %{"a" => {"Some", a}}, sim, post, {mod, claim_msg, _release_tag}) do
    assert {:reply, reply, pool} = mod.handle_call(claim_msg, {self(), make_ref()}, sim.pool)

    case post["phase"][a] do
      {"Claimed", id} -> assert reply == {:ok, @min + id}
      {"Finished", {}} -> assert reply == {:error, :exhausted}
    end

    %{sim | pool: pool}
  end

  defp replay("releaseId", _picks, sim, _post, _wire), do: sim

  defp replay("spawnVm", %{"a" => {"Some", a}}, sim, post, _wire) do
    assert {"Started", %{"pid" => model_pid}} = post["phase"][a]
    %{sim | pids: Map.put(sim.pids, model_pid, parked())}
  end

  defp replay("bindOwner", %{"a" => {"Some", a}}, sim, post, {mod, _claim_msg, _release_tag}) do
    assert {"Started", %{"id" => id, "pid" => model_pid}} = sim.pre["phase"][a]
    request = {:bind, @min + id, Map.fetch!(sim.pids, model_pid)}
    assert {:reply, :ok, pool} = mod.handle_call(request, {self(), make_ref()}, sim.pool)

    assert [real_ref] = Map.keys(pool.owners) -- Map.keys(sim.pool.owners)
    assert [model_ref] = Map.keys(post["pool"]["owners"]) -- Map.keys(sim.pre["pool"]["owners"])

    %{sim | pool: pool, refs: Map.put(sim.refs, model_ref, real_ref)}
  end

  defp replay("vmExits", %{"pid" => {"Some", model_pid}}, sim, _post, _wire) do
    send(Map.fetch!(sim.pids, model_pid), :stop)
    sim
  end

  defp replay("vmRespawns", %{"pid" => {"Some", model_pid}}, sim, post, _wire) do
    Process.exit(Map.fetch!(sim.pids, model_pid), :kill)
    assert [respawned] = MapSet.to_list(MapSet.difference(post["alive"], sim.pre["alive"]))
    %{sim | pids: Map.put(sim.pids, respawned, parked())}
  end

  defp replay("deliverMessage", _picks, sim, _post, {mod, _claim_msg, release_tag}) do
    message = hd(sim.pre["pool"]["mailbox"])
    assert {:noreply, pool} = deliver(message, sim, mod, release_tag)
    %{sim | pool: pool}
  end

  defp deliver({"Free", id}, sim, mod, release_tag),
    do: mod.handle_cast({release_tag, @min + id}, sim.pool)

  defp deliver({"Down", model_ref}, sim, mod, _release_tag) do
    real_ref = Map.fetch!(sim.refs, model_ref)
    down = assert_receive {:DOWN, ^real_ref, :process, _owner, _reason}, @down_timeout_ms
    mod.handle_info(down, sim.pool)
  end

  defp parked, do: spawn(fn -> receive(do: (:stop -> :ok)) end)

  defp world(state), do: state |> Map.fetch!(@world) |> decode()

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
