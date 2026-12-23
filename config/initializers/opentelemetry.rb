# Distributed tracing via OpenTelemetry. Traces are exported over OTLP only
# when an endpoint is configured (i.e. in deployed environments), so local
# development and tests stay quiet.
if ENV["OTEL_EXPORTER_OTLP_ENDPOINT"].present?
  require "opentelemetry/sdk"
  require "opentelemetry/exporter/otlp"
  require "opentelemetry/instrumentation/all"

  OpenTelemetry::SDK.configure do |c|
    c.service_name = ENV.fetch("OTEL_SERVICE_NAME", "attend")
    c.use_all
  end

  # Added after the fact: naming a processor in the block above would replace
  # the default one that exports.
  OpenTelemetry.tracer_provider.add_span_processor(CredentialPaths::SpanProcessor.new)
end
