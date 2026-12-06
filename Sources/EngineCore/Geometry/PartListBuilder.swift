/// Collects the parts of a mesh recipe in source order, including optional and repeated parts.
@resultBuilder
package enum PartListBuilder<Element> {
    package static func buildExpression(_ part: Element) -> [Element] { [part] }
    package static func buildBlock(_ parts: [Element]...) -> [Element] { parts.flatMap { $0 } }
    package static func buildOptional(_ parts: [Element]?) -> [Element] { parts ?? [] }
    package static func buildEither(first parts: [Element]) -> [Element] { parts }
    package static func buildEither(second parts: [Element]) -> [Element] { parts }
    package static func buildArray(_ parts: [[Element]]) -> [Element] { parts.flatMap { $0 } }
}
