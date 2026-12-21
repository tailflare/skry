// Checks a library's header together with the one it uses.

#include <type_traits>

#include "drawing.hpp"
#include "shapes.hpp"

static_assert(std::is_same_v<decltype(Drawing::Line::from), Shapes::Point>);
static_assert(std::is_same_v<decltype(Drawing::Box::span), decltype(Shapes::Span::ends)>);
static_assert(std::is_same_v<decltype(Drawing::Box::corners), Shapes::Pair<Shapes::Point>>);
static_assert(std::is_same_v<decltype(Drawing::Index::names), decltype(Shapes::Names::all)>);
static_assert(std::is_same_v<decltype(Drawing::Extra::Arrow::at), Shapes::Point>);
static_assert(std::is_base_of_v<Shapes::IShape, Shapes::IShape> && std::is_abstract_v<Drawing::ICanvas>);

int main() {
    Drawing::Line line = { { 1, 2 }, { 3, 4 }, Shapes::Fill::solid };
    Drawing::Box box = { { 1, 2 }, {} };
    Shapes::Span span = { box.span };
    Drawing::Extra::Arrow arrow = { box.corners.first, uint8_t(span.ends.second) };
    Shapes::Tint tint;
    if (tint.level != 3 || tint.mix[1] != 1 || tint.shade != Shapes::Shade::dark) return 3;
    return arrow.size == 2 && line.from.y == 2 ? 0 : 1;
}
