defmodule Skeg.MixProject do
  use Mix.Project

  def project do
    [
      app: :skeg,
      version: "1.0.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: "Elixir client for skeg: key-value and vector commands over RESP3.",
      package: package(),
      docs: [main: "readme", extras: ["README.md"]]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [{:ex_doc, "~> 0.38", only: :dev, runtime: false}]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"Skeg engine" => "https://github.com/skegdb/skeg"},
      files: ["lib", "mix.exs", "README.md", "docs/elixir-guide.md", "LICENSE", ".formatter.exs"]
    ]
  end
end
