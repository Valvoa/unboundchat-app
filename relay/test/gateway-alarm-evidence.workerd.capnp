using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
  services = [(name = "alarm-contract", worker = (
    compatibilityDate = "2026-08-28",
    compatibilityFlags = ["nodejs_compat"],
    modules = [(name = "main.js", esModule = embed "../../build/hermes-alarm-evidence/alarm-test.mjs")],
    durableObjectNamespaces = [(className = "AlarmTestGateway", uniqueKey = "synthetic-alarm-contract", enableSql = true)],
    durableObjectStorage = (localDisk = "alarm-test-storage"),
    bindings = [
      (name = "GATEWAY_RELAY", durableObjectNamespace = "AlarmTestGateway"),
      (name = "RELAY_OPERATIONAL_KEYS", text = "{\"1\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}"),
      (name = "RELAY_OPERATIONAL_KEY_VERSION", text = "1"),
      (name = "RELAY_TEST_MODE", text = "true")
    ]
  )), (name = "alarm-test-storage", disk = (path = "/tmp/w22-alarm-test-storage", writable = true))]
);
