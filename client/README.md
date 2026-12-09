# Клиент SwiftUI (этап C)

Одно приложение для iOS 17+ и macOS 14+ по `docs/05_Клиент.md`.

| Папка | Содержимое |
|---|---|
| `OfflineClearingKit/` | Swift Package с логикой без интерфейса: `ClearingProtocol` (C1), `ClientCrypto` (C2), `ClientJournal` (C3) |
| `OfflineClearing/` | Проект Xcode с приложением; пакет подключен как локальная зависимость |
| `tools/verify_payment.py` | Проверка платежа, подписанного приложением, эталоном на Python |

## Модуль протокола `ClearingProtocol`

Повторяет эталон `protocol/` на Python: форматы (сертификат 174 байта, транзакция
177 байт, QR-коды `0x01`/`0x02` в Base64URL без `=`, `entry_hash`, квитанция 130 байт),
оформление платежа (п. 4.1), 9 проверок получателя (п. 4.2), проверку цепочки журнала
и подпись запросов к узлу (`nonce ‖ SHA-256(тело)`). Подписи приводятся к малому s
(`ProtocolCrypto.normalizeLowS`), проверка отклоняет большой s.

Подпись выполняет объект с протоколом `TransactionSigner`: `SoftwareSigner` в тестах
или `DeviceKey` из криптомодуля.

Тесты читают общие векторы из `test-vectors/` в корне репозитория (T-3):

```sh
cd client/OfflineClearingKit
swift test
```

Ожидается `Executed 20 tests, with 0 failures` на Mac (один тест пропускается: там есть Secure Enclave; тест SwiftData на диске есть только на Mac) и 19 тестов на Linux. На Mac пакет использует CryptoKit и не
имеет внешних зависимостей. На Linux (без Mac) вместо CryptoKit подключается
`swift-crypto` с тем же интерфейсом, например:
`docker run --rm -v "$PWD/..":/repo -w /repo/client/OfflineClearingKit swift:6.0 swift test`.

## Криптомодуль `ClientCrypto`

`DeviceKeyManager` создает ключ участника в Secure Enclave с флагами `.privateKeyUsage`
и `.userPresence` (каждая подпись требует Face ID, Touch ID или кода) и хранит ссылку
на него в связке ключей (`KeychainStore`: data protection keychain,
`WhenUnlockedThisDeviceOnly`). Если Secure Enclave нет (симулятор), создается программный
ключ, но только когда приложение это разрешает: оно разрешает его лишь в отладочной
сборке (T-12). `DeviceKey` реализует `TransactionSigner`; подпись Secure Enclave
нормализуется к малому s в `createPayment`, `RequestSigning` и `signNormalized`.

## Журнал `ClientJournal`

`Journal` дополняет журнал записями `out` и `in` с цепочкой `entry_hash` (номера с 0),
сохраняет запись до возврата управления, отклоняет повтор той же транзакции, отдает
последнюю исходящую транзакцию для `createPayment` и данные для проверок получателя
(`receiverJournal`), проверяет цепочку и ведет статусы «не синхронизирована»,
«синхронизирована», «исполнена». `SwiftDataJournalStorage` хранит журнал в SwiftData
в папке `Application Support/Journal`; на iOS папка и файлы базы получают класс защиты
`complete` (T-14), на macOS эту роль выполняет FileVault.

## Приложение

1. Откройте `client/OfflineClearing/OfflineClearing.xcodeproj` (нужен Xcode 16 или новее).
2. Target **OfflineClearing** → **Signing & Capabilities**: Team — ваша Personal Team.
   Если Xcode пишет, что Bundle Identifier занят, замените `ru.diplom.OfflineClearing`
   на свой (например, с вашим именем в конце).
3. Схема **My Mac** → ⌘R, затем iPhone → ⌘R.

Пока в приложении один временный экран: размеры записей, ключ устройства и самопроверка
модуля протокола. Все три строки самопроверки должны быть с зелеными галочками.

### Проверка ключа устройства (C2)

1. В разделе «Ключ устройства» нажмите «Создать ключ». Вид ключа — Secure Enclave.
2. «Подписать тестовый платеж», подтвердите Touch ID или Face ID, затем «Копировать».
3. В корне репозитория: `python3 client/tools/verify_payment.py` (без аргументов строка берется из буфера обмена; нужна библиотека `cryptography`, например в `.venv`).
   Ожидается `OK: подпись ключа устройства и платеж прошли все проверки эталона на Python`.
4. Перезапустите приложение: ключ должен остаться тем же (тот же открытый ключ).

На iPhone строку удобно передать на Mac через универсальный буфер обмена.

Права уже настроены в проекте: Keychain Sharing (дает App ID на Mac, без него Secure
Enclave и Keychain падают с `-34018`), App Sandbox с камерой и исходящими соединениями,
описания доступа к камере и Face ID. Default Actor Isolation — `nonisolated`, Swift 5.
