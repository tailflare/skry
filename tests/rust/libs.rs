//! Checks a library's crate together with the one it uses.

use drawing::Drawing;
use test_shapes::Shapes;

fn main() {
    let line = Drawing::Line { from: Shapes::Point { x: 1, y: 2 }, to: Shapes::Point { x: 3, y: 4 }, fill: Shapes::Fill::solid };
    let from: &Shapes::Point = &line.from;
    let b = Drawing::Box { span: Shapes::Pair { first: 1, second: 2 }, corners: Shapes::Pair { first: line.from, second: line.to } };
    // A generic's instances are the same type in every crate
    let span = Shapes::Span { ends: b.span };
    // Drawing's own, in Shapes' namespace
    let arrow = drawing::Shapes::Extra::Arrow { at: b.corners.first, size: span.ends.second as u8 };
    let names = Shapes::Names { all: skry::Map { entries: skry::Slice::from(&[][..]) } };
    let index = Drawing::Index { names: names.all, id: Shapes::IShape::IID };
    assert!(arrow.size == 2 && from.y == 2 && line.fill == Shapes::Fill::solid);
    assert!(index.names.entries.len == 0 && index.id.data1 == 0x6B0E3F4A);
    // Drawing's text, through its embed
    let mut len = 0;
    let bytes = unsafe { drawing::drawing_unit(&mut len) };
    assert!(len > 100 && unsafe { *bytes } == 1);
    println!("ok");
}
