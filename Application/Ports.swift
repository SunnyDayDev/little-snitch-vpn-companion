/// Порты Application-слоя (§10.1 SPEC.md). Всё, что умеет сеть, диск,
/// уведомления и вызовы helper, прячется за этими протоколами — благодаря
/// чему use cases тестируются на фейках без единого системного вызова.

/// Результат обращения к foreign-маяку: либо сырое тело для классификации,
/// либо причина, по которой ответа нет.
enum BeaconFetch: Hashable, Sendable {
    case body(String)
    case offline(OfflineReason)
}

protocol BeaconProbing: Sendable {
    /// Свежая проба маяка детектора новым соединением (ephemeral) через его
    /// прокси: основной маяк, при сбое — резервный тем же путём. Отказ
    /// прокси — `.offline`, не утечка.
    func fetchTrace(for detector: DetectorConfig, timeout: Double) async -> BeaconFetch
}

/// Немаршрутизируемый ответ РУ-маяка и маяк, который его дал.
struct DirectIPRejection: Hashable, Sendable {
    let beaconURL: String
    let address: IPAddress
}

/// Ответ РУ-маяков: первый годный прямой IP и немаршрутизируемые ответы,
/// отброшенные по пути (`127.0.0.1`, частный, fake-IP — мусор от
/// прокси-клиента с TUN и т.п.) — о них координатор предупреждает в журнале.
struct DirectIPResult: Hashable, Sendable {
    var address: IPAddress?
    var rejected: [DirectIPRejection] = []

    init(address: IPAddress?, rejected: [DirectIPRejection] = []) {
        self.address = address
        self.rejected = rejected
    }
}

protocol DirectIPProbing: Sendable {
    /// Прямой IP текущей сети от РУ-маяка: основной, при отказе или
    /// немаршрутизируемом ответе — резервный. Запрос идёт напрямую, минуя
    /// системный прокси macOS и прокси детекторов. `address == nil` — сервисы
    /// недоступны или ответили не годным адресом.
    func fetchDirectIP(timeout: Double) async -> DirectIPResult
}

protocol TripwireMonitoring: Sendable {
    /// Растяжка детектора: постоянное TLS-соединение к хосту его основного
    /// маяка через его прокси, heartbeat — `GET <путь маяка>`. `onBreak`
    /// вызывается при обрыве или истечении дедлайна чтения. Повторный старт
    /// того же детектора перезапускает его растяжку.
    func start(_ id: DetectorID,
               beaconURL: String,
               proxy: ProxyConfig,
               heartbeatSeconds: Double,
               onBreak: @escaping @Sendable () -> Void) async
    func stop(_ id: DetectorID) async
    func stopAll() async
    /// Смена сети — повод переустановить все растяжки немедленно, не
    /// досиживая backoff.
    func networkPathChanged() async
}

protocol PathMonitoring: Sendable {
    /// Изменения сетевого пути. Debounce делает вызывающий.
    func start(onChange: @escaping @Sendable (NetworkPathInfo) -> Void) async
    func stop() async
}

protocol PowerMonitoring: Sendable {
    /// События системного питания (§4.2, слой 4). `onWillSleep` асинхронный
    /// намеренно: его возврат — сигнал «закрытие выполнено», и только после
    /// него (или по истечении собственного бюджета) инфраструктура
    /// подтверждает системе уход в сон.
    func start(onWillSleep: @escaping @Sendable () async -> Void,
               onDidWake: @escaping @Sendable () -> Void) async
    func stop() async
}

/// Сведения о пути для инфо-строки «Сеть» в поповере.
struct NetworkPathInfo: Hashable, Sendable {
    let isSatisfied: Bool
    let interfaceDescription: String
    let gateway: String?

    init(isSatisfied: Bool, interfaceDescription: String, gateway: String? = nil) {
        self.isSatisfied = isSatisfied
        self.interfaceDescription = interfaceDescription
        self.gateway = gateway
    }
}

enum RuleGroupGatewayError: Error, Hashable {
    case helperUnavailable(String)
    case cliFailed(String)
    case unparsableModel(String)
    /// Little Snitch запрещает доступ своему CLI (собственный тумблер LS,
    /// отдельный от одобрения helper). Проверено на целевой машине:
    /// `Error: command line tool is not authorized to make changes.`
    case cliNotAuthorized
    /// Helper не принял failsafe-конфиг (не расшифровал или не сохранил).
    case failsafeRejected(String)

    var message: String {
        switch self {
        case .helperUnavailable(let text): "helper недоступен: \(text)"
        case .cliFailed(let text): "littlesnitch вернул ошибку: \(text)"
        case .unparsableModel(let text): "не удалось разобрать модель LS: \(text)"
        case .cliNotAuthorized:
            "Little Snitch не разрешает доступ своему CLI — включи его в Little Snitch → Настройки → Безопасность"
        case .failsafeRejected(let text): "helper не принял failsafe-конфиг: \(text)"
        }
    }

    /// Признак того, что виноват не helper, а запрет со стороны Little Snitch:
    /// UI обязан показывать разные подсказки, иначе пользователь ищет проблему
    /// не там.
    var isLittleSnitchAuthorization: Bool { self == .cliNotAuthorized }

    /// Распознаёт запрет LS по тексту вывода CLI.
    static func fromCLI(_ text: String) -> RuleGroupGatewayError {
        text.lowercased().contains("not authorized")
            ? .cliNotAuthorized
            : .cliFailed(text)
    }
}

protocol RuleGroupGateway: Sendable {
    func helperVersion() async throws -> String
    func listRuleGroups() async throws -> [RuleGroup]
    func setRuleGroup(_ name: String, enabled: Bool) async throws
    /// Сбросить соединение с helper: после переустановки демона старое
    /// непригодно, а между опросами оно держит устаревший lookup.
    func resetConnection() async
}

extension RuleGroupGateway {
    func resetConnection() async {}
}

/// Статус регистрации демона в базе Background Task Management. Отражает
/// базу, а не наличие job в launchd: после `register()` демон может
/// подниматься ещё десятки секунд (замер 2026-09-09: 30 с).
enum HelperRegistrationStatus: Hashable, Sendable {
    case notRegistered
    case requiresApproval
    case enabled
    /// Система не нашла службу, но отсутствие файлов не подтверждено.
    case notFound
    case missingBundleFiles
}

/// Регистратор привилегированного helper (`SMAppService.daemon` в
/// Infrastructure). Ожидания и повторы — не здесь, а в `HelperLifecycle`.
protocol HelperRegistrar: Sendable {
    var status: HelperRegistrationStatus { get }
    /// Версия helper, лежащего в бандле приложения, — для сравнения с
    /// версией работающего демона.
    var bundledVersion: String { get }
    func register() throws
    /// Завершается асинхронно на стороне системы: статус становится
    /// `notRegistered` не сразу.
    func unregister() async throws
    /// Есть ли job демона в launchd. База BTM и launchd живут порознь:
    /// после снятия регистрации статус уже `notRegistered`, а job ещё
    /// выгружается, и регистрация в этот момент либо падает с EPERM, либо
    /// остаётся мёртвой (замер 2026-09-10). `nil` — узнать нельзя.
    func isJobLoaded() async -> Bool?
    /// Открыть раздел Системных настроек, где helper одобряют.
    func openApprovalSettings() async
}

/// Факты об установке helper, переживающие перезапуск. Решение пользователя
/// удалить helper — действие, а не предпочтение, поэтому живёт отдельно от
/// `AppSettings`: без него авто-восстановление вернуло бы демон при
/// следующем запуске.
protocol HelperInstallFacts: Sendable {
    var removedByUser: Bool { get }
    func setRemovedByUser(_ value: Bool)
}

/// Синхронизация failsafe-конфига helper (D5): dead-man's switch и закрытие
/// на загрузке ОС живут в helper и узнают о режиме только этой операцией.
/// Отдельный порт, а не расширение `RuleGroupGateway`: реактивным use cases
/// failsafe не нужен.
protocol FailsafeSyncing: Sendable {
    func syncFailsafe(_ config: FailsafeConfig) async throws
}

protocol WifiPowerGateway: Sendable {
    /// Эскалация ФТ-9: root не требуется.
    func turnWifiOff() async throws
}

/// Уведомление пользователю (ФТ-5) с категорией для отключаемых тумблеров.
struct AppNotification: Hashable, Sendable {
    enum Category: Hashable, Sendable {
        case transition
        case error
    }

    let category: Category
    let title: String
    let body: String
}

protocol NotificationPresenting: Sendable {
    func present(_ notification: AppNotification) async
}

protocol JournalStore: Sendable {
    func append(_ event: JournalEvent) async
    func recent(limit: Int) async -> [JournalEvent]
    func clear() async
}

protocol SettingsStore: Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

protocol Clock: Sendable {
    func now() async -> Instant
    func sleep(seconds: Double) async
}
