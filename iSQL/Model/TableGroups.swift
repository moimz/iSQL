import Foundation

/// 사이드바에서 한 DB 의 테이블을 이름 앞부분으로 묶어 나무로 보기 (사용자 2026-12-04).
/// im_module_naddle_abc → im ▸ module ▸ naddle ▸ abc. 서버 + DB 별로 기억하고 iCloud 로 같이
struct TableGroupSetting: Codable, Equatable {
	enum Split: String, Codable, CaseIterable {
		/// im_module_abc
		case underscore
		/// ImModuleAbc (대소문자 경계)
		case camel
		var label: String { self == .underscore ? "_ (언더바)" : "대소문자 경계" }
	}
	var split: Split = .underscore
	/// 최대 그룹 깊이 (2 ~ 4)
	var depth = 3
	var modified = Date()

	static let depths = [2, 3, 4]

	func same(as o: TableGroupSetting?) -> Bool { o.map { $0.split == split && $0.depth == depth } ?? false }
}

/// iCloud Data/TableGroups/<서버id>.json = { "DB 이름": TableGroupSetting }. 저장한 서버만 (컬럼 설정과 같이)
enum TableGroupStore {
	static var dir: URL {
		let d = StorageLocation.shared.servers.deletingLastPathComponent().appendingPathComponent("TableGroups", isDirectory: true)
		try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
		return d
	}
	static func url(_ server: UUID) -> URL { dir.appendingPathComponent(server.uuidString + ".json") }

	static func load(_ server: UUID) -> [String: TableGroupSetting] {
		let u = url(server)
		if !FileManager.default.fileExists(atPath: u.path) {
			let ph = u.deletingLastPathComponent().appendingPathComponent("." + u.lastPathComponent + ".icloud")
			if FileManager.default.fileExists(atPath: ph.path) { try? FileManager.default.startDownloadingUbiquitousItem(at: u) }
			return [:]
		}
		var out: [String: TableGroupSetting] = [:]
		var error: NSError?
		NSFileCoordinator().coordinate(readingItemAt: u, options: [], error: &error) { r in
			if let d = try? Data(contentsOf: r) { out = (try? decoder.decode([String: TableGroupSetting].self, from: d)) ?? [:] }
		}
		return out
	}

	/// 이 DB 것만 바꿔 쓴다 (nil = 그룹 보기 끔). 다른 맥이 바꾼 다른 DB 는 그대로. 합친 결과를 돌려준다
	static func save(_ server: UUID, db: String, _ setting: TableGroupSetting?) -> [String: TableGroupSetting] {
		var all = load(server)
		all[db] = setting
		let e = JSONEncoder()
		e.outputFormatting = [.prettyPrinted, .sortedKeys]
		e.dateEncodingStrategy = .iso8601
		if all.isEmpty { StorageLocation.remove(url(server)) }
		else if let d = try? e.encode(all) { StorageLocation.write(d, to: url(server)) }
		return all
	}

	private static let decoder: JSONDecoder = {
		let d = JSONDecoder()
		d.dateDecodingStrategy = .iso8601
		return d
	}()
}

/// 테이블 이름을 나무로: 사이드바가 들여쓰기 단계가 붙은 평평한 줄로 그린다 (겹친 상자보다 스크롤 · 줄 찾기가 쉽다)
enum TableGrouping {
	enum Row: Identifiable {
		/// key: 펼침 기억용 ("DB\u{1F}토막\u{1F}토막…"), title: 보이는 이름 (한 갈래로 이어진 단계는 합쳐서)
		case group(key: String, title: String, count: Int, level: Int)
		/// title: 그룹 뒤에 남은 이름
		case table(TableInfo, title: String, level: Int)

		var id: String {
			switch self {
			case .group(let key, _, _, _): "g:" + key
			case .table(let t, _, _): t.id
			}
		}
	}

	/// 이름을 토막으로. 각 토막이 이름의 어디서 시작하는지(뒤에 남은 이름을 원래 글자 그대로 보이려고)
	static func tokens(_ name: String, _ split: TableGroupSetting.Split) -> [(text: String, start: String.Index)] {
		var out: [(String, String.Index)] = []
		switch split {
		case .underscore:
			var start = name.startIndex
			var i = name.startIndex
			// 이름이 _ 로 시작하면 그 _ 는 첫 토막에 붙인다: _im_core_apps → _im ▸ core ▸ apps (im_* 그룹에 섞이지 않게, 사용자 2026-12-15)
			while i < name.endIndex, name[i] == "_" { i = name.index(after: i) }
			while i < name.endIndex {
				if name[i] == "_" {
					if start < i { out.append((String(name[start..<i]), start)) }
					start = name.index(after: i)
				}
				i = name.index(after: i)
			}
			if start < name.endIndex { out.append((String(name[start...]), start)) }
		case .camel:
			// 소문자·숫자 → 대문자, 대문자 줄 → 대문자+소문자(HTTPServer → HTTP · Server) 에서 끊는다. _ 도 끊는 자리
			let chars = Array(name.indices)
			var start: String.Index?
			// 이름 앞의 _ 는 첫 토막에 붙인다 (언더바 방식과 같게)
			var leading = true
			for (n, i) in chars.enumerated() {
				let c = name[i]
				if leading, c == "_" {
					if start == nil { start = i }
					continue
				}
				leading = false
				if c == "_" {
					if let s = start { out.append((String(name[s..<i]), s)) }
					start = nil
					continue
				}
				if let s = start, c.isUppercase, n > 0 {
					let prev = name[chars[n - 1]]
					let nextLower = n + 1 < chars.count && name[chars[n + 1]].isLowercase
					if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextLower) {
						out.append((String(name[s..<i]), s))
						start = i
						continue
					}
				}
				if start == nil { start = i }
			}
			if let s = start { out.append((String(name[s...]), s)) }
		}
		return out
	}

	private final class Node {
		let token: String
		/// 몇 번째 토막의 단계인지 (뿌리 0)
		let depth: Int
		var children: [String: Node] = [:]
		var order: [String] = []
		/// 이 단계에 바로 있는 테이블과 그 줄에 보일 이름의 시작 자리
		var tables: [(TableInfo, String.Index)] = []
		init(_ token: String, depth: Int) { self.token = token; self.depth = depth }
		var count: Int { tables.count + children.values.reduce(0) { $0 + $1.count } }
		func child(_ t: String) -> Node {
			if let c = children[t] { return c }
			let c = Node(t, depth: depth + 1); children[t] = c; order.append(t); return c
		}
	}

	static let keySeparator = "\u{1F}"

	/// 그릴 줄. 2개 이상 겹칠 때만 묶고, 테이블 없이 하위 그룹 하나뿐인 단계는 합친다. 접힌 그룹 안은 뺀다
	static func rows(db: String, tables: [TableInfo], setting: TableGroupSetting, expanded: Set<String>, baseLevel: Int = 0) -> [Row] {
		let root = Node("", depth: 0)
		for t in tables {
			let tk = tokens(t.name, setting.split)
			// 이름 끝 토막 하나는 늘 줄 이름으로 남긴다
			let n = min(setting.depth, max(0, tk.count - 1))
			var node = root
			for k in 0..<n { node = node.child(tk[k].text) }
			node.tables.append((t, n < tk.count ? tk[n].start : t.name.startIndex))
		}
		// 하나뿐인 그룹은 풀어서 부모의 테이블로 (보일 이름은 그 그룹 토막부터)
		func prune(_ node: Node) {
			for key in node.order {
				guard let c = node.children[key] else { continue }
				prune(c)
				if c.count < 2 {
					node.tables += flatten(c, from: c.depth)
					node.children[key] = nil
				}
			}
			node.order = node.order.filter { node.children[$0] != nil }
			// 그룹 이름과 똑같이 끝나는 테이블(im_member 와 im_member_* 그룹)은 그 그룹 맨 위로
			var keep: [(TableInfo, String.Index)] = []
			for (t, start) in node.tables {
				if let c = node.children[String(t.name[start...])] { c.tables.insert((t, start), at: 0) } else { keep.append((t, start)) }
			}
			node.tables = keep
		}
		func flatten(_ node: Node, from depth: Int) -> [(TableInfo, String.Index)] {
			var out: [(TableInfo, String.Index)] = []
			for (t, _) in node.tables {
				let tk = tokens(t.name, setting.split)
				out.append((t, depth - 1 < tk.count ? tk[depth - 1].start : t.name.startIndex))
			}
			for key in node.order { if let c = node.children[key] { out += flatten(c, from: depth) } }
			return out
		}
		prune(root)

		var out: [Row] = []
		func emit(_ node: Node, path: [String], level: Int) {
			// 그룹 먼저(이름 순), 그다음 테이블(원래 순서)
			for key in node.order.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
				guard var c = node.children[key] else { continue }
				var title = c.token
				var p = path + [c.token]
				// 테이블 없이 하위 그룹 하나뿐이면 합친다 (im ▸ module → im_module)
				while c.tables.isEmpty, c.order.count == 1, let only = c.children[c.order[0]] {
					title += (setting.split == .underscore ? "_" : "") + only.token
					p.append(only.token)
					c = only
				}
				let k = ([db] + p).joined(separator: keySeparator)
				out.append(.group(key: k, title: title, count: c.count, level: level))
				if expanded.contains(k) { emit(c, path: p, level: level + 1) }
			}
			for (t, start) in node.tables {
				var title = String(t.name[start...])
				if title.isEmpty { title = t.name }
				out.append(.table(t, title: title, level: level))
			}
		}
		emit(root, path: [], level: baseLevel)
		return out
	}

	/// 이 테이블이 들어갈 수 있는 모든 그룹 key (탭을 열 때 다 펼쳐 둔다 — 합쳐진 단계도 이 중 하나)
	static func groupKeys(for t: TableInfo, setting: TableGroupSetting) -> [String] {
		let tk = tokens(t.name, setting.split)
		// 이름 전체와 같은 그룹 안으로 옮겨질 수도 있으니(im_core_apps → im ▸ core ▸ apps 그룹 맨 위) 끝 토막까지
		let n = min(setting.depth, tk.count)
		return (0..<n).map { k in ([t.schema] + tk[0...k].map(\.text)).joined(separator: keySeparator) }
	}
}
