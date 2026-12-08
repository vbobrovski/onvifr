import Foundation

/// Узел разобранного XML. Имена без префиксов пространств имён —
/// так проще искать элементы, не разбираясь в namespace-ах ONVIF.
public final class XMLNode {
    public let name: String
    public private(set) var children: [XMLNode] = []
    public private(set) var attributes: [String: String] = [:]
    private var textParts: [String] = []
    private weak var parent: XMLNode?

    init(name: String, attributes: [String: String] = [:], parent: XMLNode?) {
        self.name = name
        self.attributes = attributes
        self.parent = parent
    }

    /// Значение атрибута; имя сравнивается без учёта регистра —
    /// ONVIF-устройства пишут и `token`, и `Token`.
    public func attribute(_ target: String) -> String? {
        if let exact = attributes[target] { return exact.nonEmpty }
        for (name, value) in attributes where name.lowercased() == target.lowercased() {
            return value.nonEmpty
        }
        return nil
    }

    var text: String {
        textParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func appendText(_ value: String) {
        textParts.append(value)
    }

    func add(_ child: XMLNode) {
        children.append(child)
    }

    /// Все потомки с указанным локальным именем, в порядке документа.
    public func descendants(named target: String) -> [XMLNode] {
        var found: [XMLNode] = []
        for child in children {
            if child.name == target {
                found.append(child)
            }
            found.append(contentsOf: child.descendants(named: target))
        }
        return found
    }

    public func first(named target: String) -> XMLNode? {
        descendants(named: target).first
    }

    public func value(_ target: String) -> String? {
        first(named: target)?.text.nonEmpty
    }

    /// Достраивает хвостовой текст «в начало» — нужен для смешанного содержимого.
    func prependText(_ value: String) {
        textParts.insert(value, at: 0)
    }

    var parentNode: XMLNode? { parent }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Разбор XML в дерево. Основан на `XMLParser` из Foundation — без зависимостей.
enum XMLTree {
    static func parse(_ data: Data) -> XMLNode? {
        let parser = XMLParser(data: data)
        let delegate = TreeDelegate()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return delegate.root }
        return delegate.root
    }

    static func parse(_ text: String) -> XMLNode? {
        parse(Data(text.utf8))
    }
}

private final class TreeDelegate: NSObject, XMLParserDelegate {
    var root: XMLNode?
    private var stack: [XMLNode] = []

    private func localName(_ qualified: String) -> String {
        qualified.split(separator: ":").last.map(String.init) ?? qualified
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = XMLNode(
            name: localName(elementName),
            attributes: attributeDict,
            parent: stack.last
        )
        if let parent = stack.last {
            parent.add(node)
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.appendText(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if !stack.isEmpty { stack.removeLast() }
    }
}
