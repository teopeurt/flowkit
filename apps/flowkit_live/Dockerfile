# Multi-stage local image for the FlowKit Inspector standalone host.
# Build from apps/flowkit_live only; do not publish this image.

FROM elixir:1.18.3-otp-27 AS build

ENV MIX_ENV=prod LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mix deps.compile

COPY config config
COPY lib lib
COPY scripts/standalone.exs scripts/standalone.exs
RUN mix compile --warnings-as-errors

FROM elixir:1.18.3-otp-27 AS runtime

ENV MIX_ENV=prod LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

WORKDIR /app

RUN useradd --create-home --uid 10001 flowkit

COPY --from=build /app/_build /app/_build
COPY --from=build /app/deps /app/deps
COPY mix.exs mix.lock ./
COPY config config
COPY lib lib
COPY scripts/standalone.exs scripts/standalone.exs
RUN chown -R flowkit:flowkit /app

USER flowkit

EXPOSE 4040

CMD ["mix", "run", "--no-halt", "scripts/standalone.exs"]
