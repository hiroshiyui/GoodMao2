defmodule Goodmao2.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodmao2,
      version: "1.8.1",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      package: package(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      # References name the file but not the line: `precommit` and CI run
      # `mix gettext.extract --check-up-to-date`, and with line numbers any edit that
      # merely moved a gettext call would fail it until someone re-extracted.
      gettext: [write_reference_line_numbers: false],
      listeners: [Phoenix.CodeReloader],
      # `mix test --cover` in CI publishes a report, never a gate (threshold 0): a number to
      # reach rewards tests written for the number (Baudrate 0cc11599). Derived Inspect
      # implementations are generated code, not ours to cover.
      test_coverage: [summary: [threshold: 0], ignore_modules: [~r/^Inspect\./]],
      # Dialyzer against the reviewed baseline in .dialyzer_ignore.exs: CI fails on any warning
      # not in it, and `list_unused_filters` reports an entry whose warning has gone. The PLT
      # lives in priv/plts (git-ignored) so CI can cache it by path.
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        plt_add_apps: [:mix, :ex_unit],
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true
      ]
    ]
  end

  # Project metadata. GoodMao2 is licensed under AGPL-3.0-or-later (see LICENSE).
  defp package do
    [licenses: ["AGPL-3.0-or-later"]]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Goodmao2.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test, "test.feature": :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:bcrypt_elixir, "~> 4.0"},
      {:phoenix, "~> 1.8.3"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2.7"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      # Renders the raw MIME message the Amazon SES adapter POSTs to SendRawEmail
      # (the prod mailer — config/runtime.exs). Optional dep of :swoosh.
      {:gen_smtp, "~> 1.0"},
      {:oban, "~> 2.19"},
      {:req, "~> 0.5"},
      # Web Push's `PinnedAdapter` speaks Mint directly, so it is a dependency of ours, not
      # only Req's. 1.12 is the floor: 1.11 let a trust-store end-entity certificate anchor
      # a path and skip the hostname check (CVE-2026-144982), plus six DoS fixes.
      {:mint, "~> 1.12"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      # Timezone awareness (ADR-0018). Pure-Elixir IANA tz database — no runtime HTTP —
      # backing DateTime.shift_zone/2 so stored-UTC times display in the viewer's zone.
      {:tz, "~> 0.28"},
      # Two-factor authentication (ADR-0013). WebAuthn/FIDO2 relying party (note the
      # `:wax_` app key), TOTP + QR for authenticator apps. `cbor` encodes stored COSE keys.
      {:wax_, "~> 0.7"},
      {:nimble_totp, "~> 1.0"},
      {:cbor, "~> 1.0"},
      {:eqrcode, "~> 0.2"},
      # Rust NIFs (native/goodmao2_native), toolchain pinned by rust-toolchain.toml.
      # Checked together with the `rustler` crate in the Cargo.toml (same project). The numbers
      # may differ: crate 0.39 shipped without a Hex 0.39, the Elixir side being unchanged
      # (rusterlium/rustler#773).
      {:rustler, "~> 0.38"},
      {:dns_cluster, "~> 0.3.0"},
      {:bandit, "~> 1.5"},
      # Security tooling — advisory audit of deps and a Phoenix-aware static scan.
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false},
      # Dialyzer, run by CI's static-checks job against .dialyzer_ignore.exs.
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      # Browser-driven feature tests (Wallaby + Selenium/Firefox). Excluded from `mix test`
      # by default; see `mix test.feature` and `mix selenium.setup`.
      {:wallaby, "~> 0.30", only: :test, runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      # Browser-driven feature tests. They need Firefox plus the Selenium server and
      # GeckoDriver that `mix selenium.setup` installs into tmp/selenium/, so they are
      # excluded from `mix test` (test_helper.exs) and opted into here. Not part of
      # `precommit`: the gate must stay runnable without a browser.
      "test.feature": [
        "ecto.create --quiet",
        "ecto.migrate --quiet",
        "assets.build",
        "test --only feature --include feature"
      ],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": [
        "compile",
        "tailwind goodmao2",
        "esbuild goodmao2",
        "esbuild service_worker"
      ],
      "assets.deploy": [
        "tailwind goodmao2 --minify",
        "esbuild goodmao2 --minify",
        "esbuild service_worker --minify",
        "phx.digest"
      ],
      lint: ["credo --strict"],
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format",
        "credo --strict",
        # The .pot templates must match the source. References carry no line numbers
        # (see `gettext:` in project/0), so this fails only when a message is added,
        # removed or moves file. errors.pot's hand-added msgids carry no `elixir-autogen`
        # flag, so extraction keeps them. Shelled out because extraction force-recompiles
        # the app: in this VM, after `compile` consolidated protocols, that warns and
        # leaves the protocol implementations of the recompiled modules without effect.
        "cmd mix gettext.extract --check-up-to-date",
        # Two advisory databases, deliberately: `deps.audit` (mix_audit) reads the
        # elixir-security-advisories repo, `hex.audit` reads hex.pm's own retirement +
        # advisory data. They do not agree — CVE-2026-65623 (bandit) was in hex.pm's DB
        # and absent from mix_audit's, so the gate passed on a vulnerable build.
        "deps.audit",
        # Shelled out rather than listed directly: `hex.audit` lives in the Hex archive,
        # which an alias's task lookup doesn't resolve.
        "cmd mix hex.audit",
        "sobelow --config",
        # Tests too: Elixir 1.20's type checker reports on test files, and `compile` above
        # never sees them (see AGENTS.md, "The Elixir 1.20 type checker is a reviewer").
        "test --warnings-as-errors"
      ]
    ]
  end
end
