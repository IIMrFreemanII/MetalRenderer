import EngineCore

/// A placeable version of a building interior recipe. Width and depth are in metres in the recipe's local frame.
package struct FurniturePreset {
    package let kind: FurnitureItem.Kind
    package let title: String
    package let width: Float
    package let depth: Float
    package let seed: UInt64 = 42
    package let clutter: Float = 0.8

    private static let prefix = "furniture."
    package var prefabName: String { Self.prefix + kind.rawValue }
    package var asset: String { "prefab:" + prefabName }

    package init?(asset: String) {
        let prefix = "prefab:" + Self.prefix
        guard asset.hasPrefix(prefix), let kind = FurnitureItem.Kind(rawValue: String(asset.dropFirst(prefix.count))) else { return nil }
        self.init(kind)
    }

    package init(_ kind: FurnitureItem.Kind) {
        self.kind = kind
        (title, width, depth) = switch kind {
        case .bed: ("Double bed", 1.6, 2.05)
        case .single: ("Single bed", 0.95, 2.05)
        case .nightstand: ("Nightstand", 0.45, 0.4)
        case .wardrobe: ("Wardrobe", 1.8, 0.6)
        case .sofa: ("Sofa", 2.3, 0.92)
        case .armchair: ("Armchair", 0.85, 0.85)
        case .coffeeTable: ("Coffee table", 1.1, 0.6)
        case .tvUnit: ("TV unit", 1.6, 0.45)
        case .rug: ("Rug", 2.2, 2.0)
        case .diningTable: ("Dining table", 1.4, 0.85)
        case .chair: ("Dining chair", 0.46, 0.46)
        case .kitchen: ("Kitchen cabinets", 2.8, 0.62)
        case .fridge: ("Fridge", 0.62, 0.65)
        case .bath: ("Bathtub", 1.7, 0.75)
        case .shower: ("Shower", 0.9, 0.9)
        case .wc: ("Toilet", 0.45, 0.68)
        case .basin: ("Washbasin", 0.6, 0.45)
        case .desk: ("Desk", 1.4, 0.7)
        case .officeChair: ("Office chair", 0.6, 0.6)
        case .bookcase: ("Bookcase", 0.9, 0.34)
        case .plant: ("Potted plant", 0.4, 0.4)
        case .tallPlant: ("Tall plant", 0.5, 0.5)
        case .frame: ("Picture frame", 0.8, 0.03)
        case .boxes: ("Boxes", 0.6, 0.6)
        case .deskCluster: ("Desk cluster", 3.0, 1.6)
        case .meetingTable: ("Meeting table", 3.0, 1.2)
        case .cubicle: ("Toilet cubicle", 0.92, 1.45)
        case .counter: ("Shop counter", 2.4, 0.7)
        case .rack: ("Storage rack", 1.8, 0.45)
        case .pallet: ("Pallet", 1.2, 0.8)
        case .bench: ("Bench", 1.6, 0.45)
        case .reception: ("Reception desk", 2.4, 0.8)
        case .coatRack: ("Coat rack", 0.8, 0.25)
        }
    }

    package func make() -> FurnitureItem {
        var rng = SplitMix64(seed: seed)
        return FurnitureItem.make(kind, width: width, depth: depth, rng: &rng, clutter: clutter)
    }
}
