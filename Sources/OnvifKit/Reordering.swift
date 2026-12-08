import Foundation

/// Перестановка элементов массива — общая логика перетаскивания в списке.
///
/// Отдельная функция, а не `Array.move(fromOffsets:toOffset:)`: тот живёт
/// в SwiftUI, а ядро приложения от SwiftUI не зависит и тестируется без него.
public enum Reordering {
    /// Переносит элементы с индексами `source` на место `destination`.
    /// Если `destination` за пределами массива — прижимается к краю.
    ///
    /// Индексы и назначение неверные (выходят за границы) — массив не меняется:
    /// тащить между кадрами успевает не всякий список, а падать из-за этого нельзя.
    public static func reorder<Element>(
        _ items: [Element],
        from source: IndexSet,
        to destination: Int
    ) -> [Element] {
        let valid = source.filter { items.indices.contains($0) }.sorted()
        guard !valid.isEmpty else { return items }

        let clamped = Swift.min(Swift.max(destination, 0), items.count)
        var result = items
        let moved = valid.map { items[$0] }
        for index in valid.reversed() {
            result.remove(at: index)
        }
        // Индекс назначения считается по исходному массиву: элементы,
        // которые были выше места переноса, из него уже вычлись.
        let insertion = clamped - valid.filter { $0 < clamped }.count
        result.insert(contentsOf: moved, at: Swift.min(Swift.max(insertion, 0), result.count))
        return result
    }

    /// Сдвиг одного элемента на `offset` позиций (кнопки «выше»/«ниже»).
    /// `nil` — если сдвигать некуда или индекса нет в массиве.
    public static func shiftedDestination(_ index: Int, by offset: Int, count: Int) -> Int? {
        guard count > 0, index >= 0, index < count else { return nil }
        let target = index + offset
        guard target >= 0, target < count else { return nil }
        // Перестановка «на место»: при движении вниз место считается за целью.
        return offset > 0 ? target + 1 : target
    }
}
