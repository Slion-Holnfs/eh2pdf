import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

class FieldBodyHitBoundary extends SingleChildRenderObjectWidget {
  const FieldBodyHitBoundary({super.key, required Widget super.child});

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderFieldBodyHitBoundary();
  }

  @override
  SingleChildRenderObjectElement createElement() {
    return _FieldBodyHitBoundaryElement(this);
  }
}

class _FieldBodyHitBoundaryElement extends SingleChildRenderObjectElement {
  _FieldBodyHitBoundaryElement(super.widget);

  @override
  _RenderFieldBodyHitBoundary get renderObject =>
      super.renderObject as _RenderFieldBodyHitBoundary;

  @override
  void mount(Element? parent, Object? newSlot) {
    super.mount(parent, newSlot);
    renderObject._element = this;
  }

  @override
  void activate() {
    super.activate();
    renderObject._element = this;
  }

  @override
  void deactivate() {
    renderObject._element = null;
    super.deactivate();
  }

  @override
  void unmount() {
    renderObject._element = null;
    super.unmount();
  }
}

class _RenderFieldBodyHitBoundary extends RenderProxyBox {
  Element? _element;

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (!_isInInputContainer(position)) {
      return false;
    }
    return super.hitTestChildren(result, position: position);
  }

  bool _isInInputContainer(Offset position) {
    if (!attached) {
      return true;
    }
    final RenderBox? container = _findInputContainer();
    if (container == null || !container.attached || !container.hasSize) {
      return true;
    }
    final Matrix4 transform = container.getTransformTo(this);
    final Matrix4? inverse = Matrix4.tryInvert(
      PointerEvent.removePerspectiveTransform(transform),
    );
    if (inverse == null) {
      return false;
    }
    final Offset localPosition = MatrixUtils.transformPoint(inverse, position);
    return container.size.contains(localPosition);
  }

  RenderBox? _findInputContainer() {
    final Element? root = _element;
    if (root == null) {
      return null;
    }

    Element? decoratorElement;
    void findDecorator(Element element) {
      if (decoratorElement != null) {
        return;
      }
      if (element.widget is InputDecorator) {
        decoratorElement = element;
        return;
      }
      element.visitChildElements(findDecorator);
    }

    root.visitChildElements(findDecorator);
    final Element? decorator = decoratorElement;
    if (decorator == null) {
      return null;
    }

    RenderBox? container;
    void findContainer(Element element) {
      if (container != null) {
        return;
      }
      final RenderBox? candidate = InputDecorator.containerOf(element);
      if (candidate != null && _isDescendant(candidate)) {
        container = candidate;
        return;
      }
      if (element.widget is! InputDecorator) {
        element.visitChildElements(findContainer);
      }
    }

    decorator.visitChildElements(findContainer);
    return container;
  }

  bool _isDescendant(RenderObject candidate) {
    RenderObject? current = candidate.parent;
    while (current != null) {
      if (identical(current, this)) {
        return true;
      }
      current = current.parent;
    }
    return false;
  }
}
