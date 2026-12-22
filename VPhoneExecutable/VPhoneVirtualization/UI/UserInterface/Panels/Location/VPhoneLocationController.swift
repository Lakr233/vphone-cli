//
//  VPhoneLocationController.swift
//  VPhoneVirtualization
//
//  Created by Phineas Guo on 2026/11/07.
//

import AppKit
import MapKit
import VPhoneInterfaceKit

// MARK: - Window

@MainActor
final class VPhoneLocationWindowController: NSWindowController {
    init(onApply: @escaping (Double, Double) -> Void) {
        let size = NSSize(width: 640, height: 520)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false,
        )
        panel.title = String(localized: "Custom Location", bundle: VPhoneLocalization.bundle)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        super.init(window: panel)
        panel.contentViewController = VPhoneLocationController(
            onApply: { [weak self] latitude, longitude in
                onApply(latitude, longitude)
                self?.close()
            },
            onCancel: { [weak self] in self?.close() },
        )
        panel.contentMinSize = NSSize(width: 480, height: 420)
        panel.setContentSize(size)
        panel.center()
    }

    required init?(coder: NSCoder) { nil }
}

// MARK: - Location Picker

/// Two coordinate fields and a map, each setting what the other shows.
final class VPhoneLocationController: VPhoneViewController {
    private let onApply: (Double, Double) -> Void
    private let onCancel: () -> Void

    private let latitudeField = VPhoneTextField(placeholder: VPhoneLocalization.string("−90 … 90"))
    private let longitudeField = VPhoneTextField(placeholder: VPhoneLocalization.string("−180 … 180"))
    private let showButton = VPhoneButton(VPhoneLocalization.string("Show on Map"))
    private let applyButton = VPhoneButton(VPhoneLocalization.string("Apply")).asDefault()
    private let map = MKMapView()
    private let marker = MKPointAnnotation()
    /// The map goes where the marker goes until it is moved, by hand or with
    /// Show on Map.
    private var followsMarker = true

    init(onApply: @escaping (Double, Double) -> Void, onCancel: @escaping () -> Void) {
        self.onApply = onApply
        self.onCancel = onCancel
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        for field in [latitudeField, longitudeField] {
            field.onChange = { [weak self] _ in self?.updateCoordinate() }
            field.onSubmit = { [weak self] in self?.showOnMap() }
        }
        showButton.onPress = { [weak self] in self?.showOnMap() }
        applyButton.onPress = { [weak self] in self?.apply() }
        map.delegate = self
        marker.title = VPhoneLocalization.string("Custom Location")
        let click = NSClickGestureRecognizer(target: self, action: #selector(chooseClickedPoint))
        // The map still gets the clicks, to pan and to zoom.
        click.delaysPrimaryMouseButtonEvents = false
        map.addGestureRecognizer(click)
        layOut()
        updateCoordinate()
    }

    private func layOut() {
        let fields = VPhoneStackView.horizontal(spacing: 12, alignment: .bottom, [
            Self.labeled(latitudeField, VPhoneLocalization.string("Latitude")),
            Self.labeled(longitudeField, VPhoneLocalization.string("Longitude")),
            showButton,
        ])
        latitudeField.widthAnchor.constraint(equalTo: longitudeField.widthAnchor).isActive = true

        let note = VPhoneLabel.wrapping(
            VPhoneLocalization.string("Latitude: −90…90. Longitude: −180…180. Use decimal degrees."),
            .caption,
        )
        let footer = VPhoneStackView.horizontal([
            note,
            VPhoneSpacer(),
            VPhoneButton(VPhoneLocalization.string("Cancel")) { [weak self] in self?.onCancel() }.asCancel(),
            applyButton,
        ])

        let stack = VPhoneStackView.vertical(spacing: 12, insets: NSEdgeInsets(all: 12), [])
        stack.addFullWidth(VPhoneLabel.wrapping(
            VPhoneLocalization.string("Enter coordinates or click the map to select a location."),
        ))
        for part in [fields, map, footer] {
            stack.addFullWidth(part)
        }
        for part in [fields, footer] {
            part.setHuggingPriority(.init(740), for: .vertical)
        }
        map.setContentHuggingPriority(.init(1), for: .vertical)
        view.embed(stack)
    }

    private static func labeled(_ field: VPhoneTextField, _ title: String) -> NSView {
        let stack = VPhoneStackView.vertical([VPhoneLabel(title)])
        stack.addFullWidth(field)
        field.setAccessibilityLabel(title)
        return stack
    }

    // MARK: - Coordinate

    /// What the fields say, when it is a place on the map.
    private var coordinate: CLLocationCoordinate2D? {
        guard let latitude = Double(latitudeField.text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let longitude = Double(longitudeField.text.trimmingCharacters(in: .whitespacesAndNewlines)),
              latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude), (-180...180).contains(longitude)
        else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private func updateCoordinate() {
        let coordinate = coordinate
        showButton.isEnabled = coordinate != nil
        applyButton.isEnabled = coordinate != nil
        guard let coordinate else {
            map.removeAnnotation(marker)
            return
        }
        marker.coordinate = coordinate
        if map.annotations.isEmpty {
            map.addAnnotation(marker)
        }
        if followsMarker {
            show(coordinate, span: 0.0002)
        }
    }

    @objc private func chooseClickedPoint(_ click: NSClickGestureRecognizer) {
        let coordinate = map.convert(click.location(in: map), toCoordinateFrom: map)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        latitudeField.text = String(format: "%.6f", coordinate.latitude)
        longitudeField.text = String(format: "%.6f", coordinate.longitude)
        updateCoordinate()
    }

    private func showOnMap() {
        guard let coordinate else { return }
        followsMarker = false
        show(coordinate, span: 0.05)
    }

    private func show(_ coordinate: CLLocationCoordinate2D, span: CLLocationDegrees) {
        map.setRegion(MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span),
        ), animated: false)
    }

    private func apply() {
        guard let coordinate else { return }
        onApply(coordinate.latitude, coordinate.longitude)
    }
}

// MARK: - Map

extension VPhoneLocationController: MKMapViewDelegate {
    /// Called for every move, this controller's own and those of a resized
    /// window included; the event being handled tells which is the user's.
    func mapView(_ mapView: MKMapView, regionWillChangeAnimated _: Bool) {
        guard followsMarker, !mapView.inLiveResize, let event = NSApp.currentEvent else { return }
        switch event.type {
        case .leftMouseDragged, .scrollWheel, .magnify, .smartMagnify, .rotate:
            followsMarker = false
        case .leftMouseDown, .leftMouseUp:
            followsMarker = event.clickCount < 2
        case .keyDown:
            let responder = mapView.window?.firstResponder as? NSView
            followsMarker = responder?.isDescendant(of: mapView) != true
        default:
            break
        }
    }
}
