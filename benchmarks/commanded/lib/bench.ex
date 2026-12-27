# The three workloads on Commanded and EventStore, with the library's defaults and
# a pool of 16 like the others'.
#
# Commanded does not know a repeated command, so each aggregate remembers the
# answer of every ID it has decided. That covers one aggregate, where a receipt
# of Shire covers the context. The event itself is the queued message: a
# persistent subscription would take it after the commit.

defmodule Bench.EventStore do
  use EventStore, otp_app: :bench_commanded
end

defmodule Bench.Deposit do
  defstruct [:id, :account]
end

defmodule Bench.Deposited do
  @derive Jason.Encoder
  defstruct [:id, :account, :balance]
end

defmodule Bench.Issue do
  defstruct [:id, :customer]
end

defmodule Bench.Issued do
  @derive Jason.Encoder
  defstruct [:id, :customer, :open]
end

defmodule Bench.OverLimit do
  @derive Jason.Encoder
  defstruct [:id, :customer]
end

defmodule Bench.Account do
  defstruct balance: 0, seen: %{}

  def execute(%{seen: seen, balance: balance}, %Bench.Deposit{id: id, account: account}) do
    case seen do
      %{^id => answer} -> {:error, {:seen, answer}}
      _ -> %Bench.Deposited{id: id, account: account, balance: balance + 1}
    end
  end

  def apply(state, %Bench.Deposited{id: id, balance: balance}) do
    %{state | balance: balance, seen: Map.put(state.seen, id, {:accepted, balance})}
  end
end

defmodule Bench.Customer do
  # The limit is a constant here. The SQL and Shire read it from a row.
  defstruct open: 0, credit: 1000, seen: %{}

  def execute(%{seen: seen} = state, %Bench.Issue{id: id, customer: customer}) do
    case seen do
      %{^id => answer} ->
        {:error, {:seen, answer}}

      _ when state.open + 100 <= state.credit ->
        %Bench.Issued{id: id, customer: customer, open: state.open + 100}

      # A refusal is recorded too, as the others record it.
      _ ->
        %Bench.OverLimit{id: id, customer: customer}
    end
  end

  def apply(state, %Bench.Issued{id: id, open: open}) do
    %{state | open: open, seen: Map.put(state.seen, id, {:accepted, open})}
  end

  def apply(state, %Bench.OverLimit{id: id}) do
    %{state | seen: Map.put(state.seen, id, :refused)}
  end
end

# A transfer spans two aggregates, so it is two commands and two commits. The
# payer's account decides, and what follows the first event sends the second
# command. Both forms are at least once, and the wallet knows a repeated credit.

defmodule Bench.Withdraw do
  defstruct [:id, :from, :to]
end

defmodule Bench.Credit do
  defstruct [:id, :account]
end

defmodule Bench.Withdrawn do
  @derive Jason.Encoder
  defstruct [:id, :from, :to, :balance]
end

defmodule Bench.Credited do
  @derive Jason.Encoder
  defstruct [:id, :account]
end

defmodule Bench.TooLittle do
  @derive Jason.Encoder
  defstruct [:id, :from]
end

defmodule Bench.Wallet do
  defstruct balance: 100, seen: %{}, credits: %{}

  def execute(%{seen: seen, balance: balance}, %Bench.Withdraw{id: id, from: from, to: to}) do
    case seen do
      %{^id => answer} -> {:error, {:seen, answer}}
      _ when balance < 10 -> %Bench.TooLittle{id: id, from: from}
      _ -> %Bench.Withdrawn{id: id, from: from, to: to, balance: balance - 10}
    end
  end

  def execute(%{credits: credits}, %Bench.Credit{id: id, account: account}) do
    if is_map_key(credits, id), do: [], else: %Bench.Credited{id: id, account: account}
  end

  def apply(state, %Bench.Withdrawn{id: id, balance: balance}) do
    %{state | balance: balance, seen: Map.put(state.seen, id, {:accepted, balance})}
  end

  def apply(state, %Bench.TooLittle{id: id}) do
    %{state | seen: Map.put(state.seen, id, :refused)}
  end

  def apply(state, %Bench.Credited{id: id}) do
    %{state | balance: state.balance + 10, credits: Map.put(state.credits, id, true)}
  end
end

defmodule Bench.Router do
  use Commanded.Commands.Router

  identify(Bench.Account, by: :account, prefix: "account-")
  identify(Bench.Customer, by: :customer, prefix: "customer-")
  identify(Bench.Wallet, by: &__MODULE__.wallet/1, prefix: "wallet-")
  dispatch([Bench.Withdraw, Bench.Credit], to: Bench.Wallet)
  dispatch(Bench.Deposit, to: Bench.Account)
  dispatch(Bench.Issue, to: Bench.Customer)

  def wallet(%Bench.Withdraw{from: from}), do: from
  def wallet(%Bench.Credit{account: account}), do: account
end

defmodule Bench.App do
  use Commanded.Application,
    otp_app: :bench_commanded,
    event_store: [
      adapter: Commanded.EventStore.Adapters.EventStore,
      event_store: Bench.EventStore
    ]

  router(Bench.Router)
end

# As the guides do it.
defmodule Bench.Transfers do
  use Commanded.ProcessManagers.ProcessManager,
    application: Bench.App,
    name: "transfers"

  @derive Jason.Encoder
  defstruct []

  def interested?(%Bench.Withdrawn{id: id}), do: {:start, id}
  def interested?(%Bench.Credited{id: id}), do: {:stop, id}
  def interested?(_), do: false

  def handle(%__MODULE__{}, %Bench.Withdrawn{id: id, to: to}) do
    %Bench.Credit{id: id, account: to}
  end
end

# Tuned for this: no state for each transfer, 16 at once, and one checkpoint for
# many events. After a crash more of them come again, which the wallet knows.
defmodule Bench.Crediting do
  use Commanded.Event.Handler,
    application: Bench.App,
    name: "crediting",
    concurrency: 16,
    subscription_opts: [buffer_size: 10, checkpoint_threshold: 100, checkpoint_after: 200]

  def partition_by(%Bench.Withdrawn{to: to}, _), do: to
  def partition_by(%{id: id}, _), do: id

  def handle(%Bench.Withdrawn{id: id, to: to}, _) do
    Bench.App.dispatch(%Bench.Credit{id: id, account: to})
  end
end

defmodule Bench do
  @deposited """
  SELECT concat_ws(',', count(*), (SELECT sum(top) FROM t), (SELECT count(*) FROM t WHERE top <> n))
  FROM e
  """

  @invoiced """
  SELECT concat_ws(',', coalesce(sum(n), 0), count(*) FILTER (WHERE n > 10), count(*) FILTER (WHERE n < 10))
  FROM (SELECT count(*) AS n FROM e WHERE event_type LIKE '%Issued' GROUP BY d->>'customer') AS i
  """

  @unsettled """
  SELECT concat_ws(',', count(*) FILTER (WHERE event_type LIKE '%Withdrawn')
    - count(*) FILTER (WHERE event_type LIKE '%Credited'),
    (SELECT stream_version FROM public.streams WHERE stream_id = 0)
    - (SELECT coalesce(min(last_seen), 0) FROM public.subscriptions))
  FROM public.events
  """

  @transferred """
  SELECT concat_ws(',', count(*) FILTER (WHERE event_type LIKE '%Withdrawn'),
    count(DISTINCT d->>'id') FILTER (WHERE event_type LIKE '%Credited')
      - count(*) FILTER (WHERE event_type LIKE '%Withdrawn'),
    count(*) FILTER (WHERE (d->>'balance')::bigint < 0)) FROM e
  """

  @events """
  WITH e AS (SELECT event_type, convert_from(data, 'UTF8')::jsonb AS d FROM public.events),
  t AS (SELECT count(*) AS n, max((d->>'balance')::bigint) AS top FROM e GROUP BY d->>'account')
  """

  def main do
    config = [
      serializer: Commanded.Serialization.JsonSerializer,
      hostname: System.fetch_env!("BENCH_HOST"),
      username: "postgres",
      password: "bench",
      database: "postgres",
      pool_size: 16
    ]

    Application.put_env(:bench_commanded, Bench.EventStore, config)
    :ok = EventStore.Tasks.Init.exec(Bench.EventStore.config(), quiet: true)
    {:ok, _} = Bench.App.start_link()

    # Its own connection, for what the harness asks.
    {:ok, db} =
      config
      |> Keyword.take([:hostname, :username, :password, :database])
      |> Keyword.put(:pool_size, 1)
      |> Postgrex.start_link()

    query = fn sql ->
      case Postgrex.query!(db, sql, [], timeout: 120_000).rows do
        [[text]] -> text
        _ -> ""
      end
    end

    {step, check, unsettled} =
      case System.fetch_env!("BENCH_WORKLOAD") do
        "guarantee" -> {&deposit/2, @events <> @deposited, "SELECT '0,0'"}
        "rule" -> {&issue/2, @events <> @invoiced, "SELECT '0,0'"}
        "transfer" -> {&transfer/2, @events <> @transferred, @unsettled}
      end

    if System.fetch_env!("BENCH_WORKLOAD") == "transfer" do
      {:ok, _} =
        case System.fetch_env!("BENCH_SYSTEM") do
          "commanded" -> Bench.Transfers.start_link()
          "commanded_tuned" -> Bench.Crediting.start_link()
        end
    end

    :bench_load.run(step, query, check, unsettled)
  end

  defp deposit(id, account), do: send_command(%Bench.Deposit{id: id, account: account})
  defp issue(id, customer), do: send_command(%Bench.Issue{id: id, customer: customer})

  defp transfer(id, pair) do
    [from, to] = String.split(pair, " ")
    send_command(%Bench.Withdraw{id: id, from: from, to: to})
  end

  defp send_command(command) do
    case Bench.App.dispatch(command, returning: :events) do
      {:ok, [%Bench.Deposited{balance: balance}]} -> {:accepted, balance}
      {:ok, [%Bench.Issued{open: open}]} -> {:accepted, open}
      {:ok, [%Bench.OverLimit{}]} -> :refused
      {:ok, [%Bench.Withdrawn{balance: balance}]} -> {:accepted, balance}
      {:ok, [%Bench.TooLittle{}]} -> :refused
      {:error, {:seen, answer}} -> answer
      {:error, :too_many_attempts} -> :busy
      {:error, error} -> {:failed, inspect(error)}
    end
  end
end
