import Foundation
import Observation

/// 창 하나의 상태: 여러 서버에 동시에 접속해 두고, 제목바 메뉴로 오간다
@Observable
final class WindowModel {
	/// 서버 id → 접속 (접속 중이거나 실패한 것만 있다)
	private(set) var sessions: [UUID: Session] = [:]
	/// 지금 보고 있는 서버 (nil 이면 퀵 커넥트 화면)
	private(set) var currentID: UUID? { didSet { recordConnections() } }

	/// 오른쪽 분할에 둔 탭 (순서대로)과 그중 보이는 탭, 초점이 있는 쪽
	var parkedTabs: [ParkedTab] = []
	var parkedActive: ParkedTab?
	var splitFocus: SplitSide = .left
	/// 콘솔 패널 (하단바 아래, ⇧⌘L)
	var showConsole = false
	/// ⌘K 빠른 열기 창
	var showQuickOpen = false
	/// 오른쪽 분할 칸의 테이블 정보 패널 (왼쪽은 Session.showTableInfo). 이 맥에만 기억
	var showRightInfo = UserDefaults.standard.object(forKey: "showTableInfoRight") as? Bool ?? true {
		didSet { UserDefaults.standard.set(showRightInfo, forKey: "showTableInfoRight") }
	}
	/// 양쪽 표 스크롤 맞추기 (오른쪽 탭바 끝 버튼)
	var scrollSync = false {
		didSet { applyScrollLink() }
	}
	/// 쿼리 결과가 왼쪽 칸을 덮고 있으면 맞추기를 잠시 멈춘다 (가려진 표끼리 맞추면 풀린 것처럼 보였다)
	var scrollPaused = false {
		didSet { if scrollPaused != oldValue { applyScrollLink() } }
	}
	private func applyScrollLink() {
		scrollLink.enabled = scrollSync && !scrollPaused
		if scrollLink.enabled { scrollLink.alignRightToLeft() }
	}
	@ObservationIgnored let scrollLink = ScrollLink()

	/// 왼쪽 사이드바가 서버 목록인지 테이블 목록인지 (접속한 서버가 있을 때 위쪽 [서버 | 테이블] 로 바꾼다)
	var sidebarMode: SidebarMode = .servers

	/// 서버 목록 맨 위 "새 접속" 줄의 id (저장된 서버와 겹치지 않는 고정값)
	static let newConnectionID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

	/// 퀵 커넥트 화면: 왼쪽 목록에서 고른 저장된 서버 (newConnectionID·nil 이면 새 접속 draft). 앱을 켜면 새 접속
	var selectedServerID: UUID? = WindowModel.newConnectionID
	/// 저장하지 않은 새 접속 내용 (화면을 오가도 남게)
	var draft = Server()
	/// 저장하지 않은 접속의 비밀번호 (다시 시도할 때 쓴다, 메모리에만)
	@ObservationIgnored private var secrets: [UUID: (mysql: String?, ssh: String?)] = [:]

	/// 그룹 추가 시트를 띄웠는지, 추가하면 알려 줄 곳 (퀵 커넥트 폼이 새 그룹을 고르게)
	var addingGroup = false
	/// 서버 내보내기·가져오기 시트 (파일 메뉴, .isql 더블클릭)
	var transfer: ServerTransferRequest?
	@ObservationIgnored var onGroupAdded: ((String) -> Void)?

	var current: Session? { currentID.flatMap { sessions[$0] } }

	func addGroup(then: ((String) -> Void)? = nil) {
		onGroupAdded = then
		addingGroup = true
	}

	/// 퀵 커넥트로 접속한 것(목록에 없는 서버)을 그룹 없이 저장한다. 입력했던 비밀번호도 키체인에 넣는다
	func saveUnsaved(_ id: UUID, to store: ServerStore) {
		guard var server = sessions[id]?.server else { return }
		server.group = ""
		let pw = secrets[id]
		Keychain.set(pw?.mysql, for: server.mysqlPasswordKey)
		Keychain.set(server.ssh.enabled ? pw?.ssh : nil, for: server.sshSecretKey)
		store.save(server)
		if draft.id == server.id { draft = Server() }
	}

	func state(_ id: UUID) -> Session.State? { sessions[id]?.state }

	/// 앱이 막 열릴 때 파일로 열렸으면 자동 접속이 그 화면을 가로채지 않게
	@ObservationIgnored private var openedFile = false

	/// 파일 열기 (Finder 두 번 누르기·다음으로 열기, Dock 아이콘·창에 끌어 놓기): .isql 은 가져오기, SQLite 는 그 서버로
	@MainActor
	func openFile(_ url: URL, store: ServerStore) {
		guard url.isFileURL else { return }
		if url.pathExtension.lowercased() == "isql" { transfer = .importFile(url); return }
		openedFile = true
		Task { await openSQLiteFile(url, store: store) }
	}

	@MainActor
	private func openSQLiteFile(_ url: URL, store: ServerStore) async {
		guard await SQLiteFile.checkOrAlert(url) else { return }
		// 저장한 서버의 파일이면 그 서버로 접속
		if let s = SQLiteFile.server(for: url, in: store.servers) {
			selectedServerID = s.id
			open(s)
			return
		}
		// 처음 보는 파일: 새 접속 칸에 경로·이름을 채워 둔다 (저장·접속은 사용자가)
		guard await SQLiteFile.confirmSyncedFolder(url, create: false) else { return }
		var s = Server()
		s.kind = SQLKind.sqlite.rawValue
		s.path = Server.abbreviatedPath(url.path)
		s.name = url.deletingPathExtension().lastPathComponent
		draft = s
		selectedServerID = Self.newConnectionID
		goHome()
		sidebarMode = .servers
	}


	/// 그 서버로 옮긴다. 접속돼 있지 않으면 접속한다.
	/// 비밀번호를 주면 그것을, 안 주면 앞서 받은 것이나 키체인 것을 쓴다
	@MainActor
	func open(_ server: Server, mysqlPassword: String? = nil, sshSecret: String? = nil, given: Bool = false, focus: Bool = true) {
		if given { secrets[server.id] = (mysqlPassword, sshSecret) }
		if focus { currentID = server.id }
		if let s = sessions[server.id] {
			switch s.state {
			case .connected, .connecting: return
			default: break
			}
		}
		let pw = secrets[server.id] ?? (Keychain.get(server.mysqlPasswordKey), Keychain.get(server.sshSecretKey))
		let s = sessions[server.id] ?? Session()
		let sid = server.id
		s.focusParked = { [weak self] tab in self?.focusParked(ParkedTab(server: sid, tab: tab)) }
		s.closeParkedTab = { [weak self] tab in self?.closeParked(ParkedTab(server: sid, tab: tab)) }
		// 사이드바 "오른쪽 분할에 열기": 왼쪽에 열려 있으면 그 탭의 사본을, 아니면 새로 열어 오른쪽으로
		s.openInSplit = { [weak self, weak s] t in
			guard let self, let s else { return }
			if let tab = s.tabs.first(where: { Session.tableID(ofTab: $0) == t.id }) {
				self.duplicateToRight(tab, from: s)
			} else {
				s.openTab(t)
				if let tab = s.activeTab { self.park(tab, from: s) }
			}
		}
		// SSH 터널이 끊기면 그 서버를 보고 있었을 때 서버 정보 화면으로 (사용자 2026-11-30)
		s.onLost = { [weak self] in
			guard let self, self.currentID == sid else { return }
			self.showCurrentServerInfo(saved: AppState.shared.store?.servers.contains { $0.id == sid } ?? true)
		}
		sessions[server.id] = s
		recordConnections()
		Task { await s.connect(server, mysqlPassword: pw.mysql, sshSecret: pw.ssh) }
	}

	/// 로그인 시트에서 다시 접속: 아이디·비밀번호를 바꿔 접속하고, 되면(저장을 골랐으면) 서버 정보·키체인을 고친다
	@MainActor
	func retryLogin(_ server: Server, user: String, password: String, save: Bool, store: ServerStore) async {
		var s = server
		s.user = user
		let ssh = secrets[s.id]?.ssh ?? Keychain.get(s.sshSecretKey)
		disconnect(s.id)
		open(s, mysqlPassword: password, sshSecret: ssh, given: true)
		await waitSettled(s.id)
		guard save, sessions[s.id]?.state == .connected, store.servers.contains(where: { $0.id == s.id }) else { return }
		store.save(s)
		Keychain.set(password, for: s.mysqlPasswordKey)
	}

	/// 접속해 있는 서버·보는 서버를 적어 둔다 (다음에 앱을 열 때 다시 접속)
	private func recordConnections() {
		AutoConnect.record(connected: Array(sessions.keys), viewing: currentID)
	}

	/// 앱을 열 때: 보여 줄 서버를 먼저 접속해 띄우고, 나머지는 뒤에서 차례로 (첫 창만)
	@MainActor
	func autoConnect(saved: [Server]) async {
		guard !AutoConnect.didRun, !AutoConnect.testing else { return }
		AutoConnect.didRun = true
		let plan = AutoConnect.plan(saved: saved)
		guard let first = plan.first else { return }
		open(first, focus: !openedFile && currentID == nil)
		// 나머지도 미리 "접속 대기" 로 넣어 둔다: 제목 서버 메뉴에 처음부터 다 보이고, 거기서 고르면 바로 접속 (사용자 2026-11-30)
		let rest = plan.dropFirst().filter { sessions[$0.id] == nil }
		for s in rest { sessions[s.id] = Session() }
		await waitSettled(first.id)
		for s in rest {
			// 기다리는 사이 사용자가 먼저 골라 접속했거나(접속 중 · 끝남) 메뉴에서 닫았으면 건너뛴다
			guard sessions[s.id]?.state == .idle else { continue }
			open(s, focus: false)
			await waitSettled(s.id)
		}
	}

	/// 접속이 끝날(되거나 실패할) 때까지 (최대 30초)
	@MainActor
	private func waitSettled(_ id: UUID) async {
		for _ in 0..<300 {
			guard let s = sessions[id] else { return }
			if case .connecting = s.state { try? await Task.sleep(for: .milliseconds(100)) } else if s.state == .idle { try? await Task.sleep(for: .milliseconds(100)) } else { return }
		}
	}

	func disconnect(_ id: UUID) {
		// 오른쪽에 둔 그 서버 탭도 닫힌다
		for p in parkedTabs where p.server == id { removeParked(p) }
		sessions[id]?.disconnect()
		sessions[id] = nil
		secrets[id] = nil
		if currentID == id { currentID = nil }
		recordConnections()
	}

	/// 퀵 커넥트 화면으로 (접속은 그대로 둔다)
	func goHome() { currentID = nil }

	/// 보던 접속의 서버 정보 화면으로 (접속은 그대로): 저장한 서버면 목록에서 그 서버를, 아니면 새 접속 칸에 그 정보를
	/// (사용자 2026-11-18: 접속 중 서버 목록으로 가면 새 접속이 아니라 접속한 서버가 골라진 화면)
	func showCurrentServerInfo(saved: Bool) {
		guard let s = current?.server else { goHome(); return }
		if saved { selectedServerID = s.id } else { draft = s; selectedServerID = Self.newConnectionID }
		goHome()
	}

	/// 서버 목록에서 고른 서버(빠른 접속이면 새 접속 칸의 서버)가 접속 중이면 그 서버 화면으로 (사이드바 [테이블], 사용자 2026-11-18).
	/// 접속 중이 아니면 그대로 → 사이드바는 "접속한 서버가 아닙니다"
	func returnToSelectedConnection() {
		guard currentID == nil else { return }
		let id = selectedServerID == Self.newConnectionID ? draft.id : selectedServerID
		if let id, sessions[id]?.isConnected == true { currentID = id }
	}

	/// 새 접속 화면. 새 접속 칸에 접속 중인 서버 정보(저장 안 한 빠른 접속)가 들어 있으면 빈 칸으로
	func newConnection() {
		if sessions[draft.id] != nil { draft = Server() }
		currentID = nil
		selectedServerID = Self.newConnectionID
	}

	/// 사이드바 "새 접속" 을 눌렀을 때 (이미 골라져 있어 선택이 안 바뀌는 경우까지):
	/// 접속한 서버를 보던 중이거나, 새 접속 칸에 접속 중인 빠른 접속 정보가 있으면 빈 새 접속 화면으로
	func newConnectionTapped() {
		if currentID != nil || sessions[draft.id] != nil { newConnection() }
	}

	/// 접속을 끊고 그 설정을 퀵 커넥트 화면에서 고친다
	func edit(_ server: Server, saved: Bool) {
		disconnect(server.id)
		if saved { selectedServerID = server.id } else { draft = server; selectedServerID = Self.newConnectionID }
	}
}

enum SidebarMode { case servers, tables }

/// 오른쪽 분할(임시 영역)에 둔 탭: 어느 서버의 어느 탭인지
struct ParkedTab: Hashable {
	let server: UUID
	let tab: String
	/// 탭바용 id (서버가 달라도 겹치지 않게)
	var key: String { server.uuidString + "|" + tab }
}

/// 왼쪽·오른쪽 중 초점이 있는 쪽. 활성 탭은 양쪽을 통틀어 하나 (초점 쪽에서 고른 탭)
enum SplitSide { case left, right }

/// 오른쪽 분할: 서버를 바꿔도 그대로 있는 임시 영역. 탭은 각자 자기 서버 Session 의 데이터를 쓴다
extension WindowModel {
	var hasSplit: Bool { !parkedTabs.isEmpty }

	/// 왼쪽 탭을 오른쪽으로 옮긴다 (before 탭 앞에, nil 이면 맨 뒤)
	func park(_ tab: String, from session: Session, before: ParkedTab? = nil) {
		guard let id = session.server?.id else { return }
		let p = ParkedTab(server: id, tab: tab)
		session.park(tab)
		if !parkedTabs.contains(p) {
			if let b = before, let j = parkedTabs.firstIndex(of: b) { parkedTabs.insert(p, at: j) } else { parkedTabs.append(p) }
		}
		parkedActive = p
		splitFocus = .right
	}

	/// 왼쪽 탭의 사본을 오른쪽에 (같은 테이블을 다른 조건으로 나란히 보기)
	func duplicateToRight(_ tab: String, from session: Session) {
		guard let id = session.server?.id, let copy = session.duplicateToParked(tab) else { return }
		let p = ParkedTab(server: id, tab: copy)
		parkedTabs.append(p)
		parkedActive = p
		splitFocus = .right
	}

	/// 오른쪽 탭을 그 서버의 왼쪽 탭으로 돌려놓는다 (서버는 바꾸지 않는다). 오른쪽 탭 닫기에서
	func returnParked(_ p: ParkedTab) {
		removeParked(p)
		sessions[p.server]?.unpark(p.tab)
	}

	/// 오른쪽 탭 순서 바꾸기 (끌어 놓기)
	func moveParked(_ p: ParkedTab, before: ParkedTab?) {
		guard p != before, let i = parkedTabs.firstIndex(of: p) else { return }
		parkedTabs.remove(at: i)
		if let b = before, let j = parkedTabs.firstIndex(of: b) { parkedTabs.insert(p, at: j) } else { parkedTabs.append(p) }
	}

	/// 오른쪽 탭을 왼쪽으로. 다른 서버 탭이면 그 서버로 바꾼 뒤 그 서버 왼쪽 탭에 넣는다 (그때 before 는 무시)
	@MainActor
	func unpark(_ p: ParkedTab, before: String? = nil) {
		guard let s = sessions[p.server] else { removeParked(p); return }
		removeParked(p)
		let sameServer = currentID == p.server
		if !sameServer, let server = s.server { open(server) }
		s.unpark(p.tab, before: sameServer ? before : nil)
		splitFocus = .left
	}

	/// 오른쪽 탭 닫기 (저장 안 한 변경 확인은 부르는 쪽에서)
	func closeParked(_ p: ParkedTab) {
		sessions[p.server]?.closeParked(p.tab)
		removeParked(p)
	}

	/// 오른쪽 탭을 고른다
	func focusParked(_ p: ParkedTab) {
		guard parkedTabs.contains(p) else { return }
		parkedActive = p
		splitFocus = .right
	}

	/// 목록에서만 뺀다 (보이던 탭이면 옆 탭을 보이고, 다 빠지면 분할이 닫히고 초점은 왼쪽)
	func removeParked(_ p: ParkedTab) {
		guard let i = parkedTabs.firstIndex(of: p) else { return }
		parkedTabs.remove(at: i)
		if parkedActive == p { parkedActive = parkedTabs.isEmpty ? nil : parkedTabs[min(i, parkedTabs.count - 1)] }
		if parkedTabs.isEmpty { splitFocus = .left }
	}
}

