defmodule Bench.MixProject do
  use Mix.Project

  def project do
    [
      app: :bench_commanded,
      version: "0.1.0",
      elixir: "~> 1.18",
      # The load generator is the one file that every client compiles.
      erlc_paths: ["../gleam/src"],
      deps: [
        {:commanded, "1.4.12"},
        {:eventstore, "1.4.12"},
        {:commanded_eventstore_adapter, "1.4.3"},
        {:jason, "~> 1.4"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
