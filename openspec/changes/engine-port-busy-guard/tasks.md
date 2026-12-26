# Задачи

- [x] `shim.c`: `loopback_port_busy` + проверка `service_port`/`control_port`/TCP-`monitor_port` до `qemu_init`, отказ `set_failure("port-busy", …)`
- [x] `QEMUKit`: `lastErrorCode` документирует `port-busy`; тест `testStartRefusesBusyForwardedPort` (`swift test` 12/12)
- [x] `EngineController`: `port-busy` — `log.warn` и текст ошибки из `QEMU.lastError`
- [x] `make test-fast` — 258/258, `make build` — без ошибок
- [ ] На iPhone: повторная проверка после установки — при одном экземпляре ядро стартует, при занятом порте приложение не вылетает
