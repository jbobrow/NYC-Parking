import SwiftUI
import UIKit

/// What a version brings, shown once over the whole app to people who
/// updated to it. Most updates arrive on their own, so this is the only way
/// they'd hear about them.
struct WhatsNew: Identifiable {
    struct Item: Identifiable {
        let icon: String
        let title: String
        let detail: String

        var id: String { title }

        /// `icon` from SF Symbols, or from the app's own symbols (the asset
        /// catalog) where SF Symbols has none, like the hydrant.
        var image: Image {
            UIImage(systemName: icon) != nil ? Image(systemName: icon) : Image(icon)
        }
    }

    let version: String
    let items: [Item]

    var id: String { version }

    /// Every version with something to show. A version without an entry
    /// shows nothing.
    static let releases: [WhatsNew] = [
        WhatsNew(version: "1.8", items: [
            Item(icon: "location.fill", title: "The rules right where you are",
                 detail: "Parking at a curb you're standing by? See the hydrant, school or bus stop zone at that very spot, and any just next to it."),
            Item(icon: "car.fill", title: "Your car, where you left it",
                 detail: "Park Here puts the car at your spot on the curb, and reminders count the rules there. Drag it along the block and they follow."),
            Item(icon: "steeringwheel", title: "Slow down, see more",
                 detail: "Looking for a spot in drive mode? The map moves in close and calls out the hydrants and no standing zones beside you and coming up."),
            Item(icon: "parkingsign", title: "Park here?",
                 detail: "When your drive ends, NYC Parking asks if you're parking, and tells you what to know about that spot first."),
        ]),
        WhatsNew(version: "1.7.3", items: [
            Item(icon: "hydrant", title: "Fire hydrants",
                 detail: "Zoom in to see the 15 feet on either side of every hydrant in red, where you can't park. Shown in Long-term parking and Day parking."),
        ]),
        WhatsNew(version: "1.7.1", items: [
            Item(icon: "steeringwheel", title: "Hard to miss when you drive",
                 detail: "When in the app and on the road, a new card asks if you'd like to enter driving mode. A little haptic feedback is a friendly nudge as well."),
            Item(icon: "timer", title: "Drive mode starts on its own",
                 detail: "The Drive mode button defaults to start after 10 seconds. It shows the rules on both sides of the street without you needing to touch the screen. Tap \"not now\" or end driving mode to return to bird's eye view."),
            Item(icon: "calendar.badge.checkmark", title: "2027 holidays at the ready",
                 detail: "Next year's alternate side parking holidays from NYC DOT are in, so you'll know when street cleaning is off and when meters are free."),
        ]),
        WhatsNew(version: "1.7", items: [
            Item(icon: "box.truck", title: "Truck loading zones",
                 detail: "Curbs kept for trucks loading are on the map with their hours, drawn where their signs say."),
            Item(icon: "exclamationmark.octagon", title: "Every sign on the block",
                 detail: "Bus stops, fire zones, taxi stands, police and school staff spots, and No Standing Anytime. Zoom in to see where each one runs."),
            Item(icon: "creditcard", title: "Pay with ParkNYC",
                 detail: "On a metered block, one tap copies its zone number and opens ParkNYC, ready to paste."),
            Item(icon: "clock", title: "Time limits",
                 detail: "On blocks with 1- or 2-hour parking, NYC Parking tells you when your time is up, counting from when you parked."),
            Item(icon: "moon.stars", title: "Seasons and overnight cleaning",
                 detail: "Beach weekend rules apply only in summer, and midnight street cleaning now shows on thousands more blocks."),
        ]),
        WhatsNew(version: "1.6", items: [
            Item(icon: "clock", title: "Day parking",
                 detail: "Parking for a few hours? Every block shows whether you can stay the whole time: free, paid or no parking. Set how long with − and +."),
            Item(icon: "calendar", title: "Plan a trip into the city",
                 detail: "Tap Now to pick a day and time, and see where you'll be able to park when you get there."),
            Item(icon: "steeringwheel", title: "Drive mode follows the map",
                 detail: "Each side of the street shows what your view is about: days until you'd move, free or paid for your stay, or its cleaning days in their colors."),
        ]),
        WhatsNew(version: "1.5", items: [
            Item(icon: "car.2", title: "More than one car",
                 detail: "Park all your cars from one phone. Tap Park Here on a new block and choose Park Another Car, then pick which car each time you park. Each gets its own reminders."),
            Item(icon: "arrow.triangle.turn.up.right.diamond", title: "Find each car",
                 detail: "Tap the car button to see where every car is and when it has to move, with directions to each."),
        ]),
        WhatsNew(version: "1.4", items: [
            Item(icon: "alarm", title: "Repark alarm",
                 detail: "Double-parked through street cleaning? An alarm rings before it ends, even on silent, and counts down on your Lock Screen until then (iOS 26)."),
            Item(icon: "bell.badge", title: "Set in one tap",
                 detail: "From half an hour before cleaning on your car's block, NYC Parking offers the alarm. Choose how many minutes early; your choice is remembered."),
        ]),
    ]

    static var currentVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    /// This version's entry, if it has one.
    static var current: WhatsNew? {
        releases.first { $0.version == currentVersion }
    }
}

/// The version's highlights, in the look of the first-launch walkthrough.
struct WhatsNewView: View {
    let whatsNew: WhatsNew
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        ForEach(MoveUrgency.allCases, id: \.self) { u in
                            Capsule().fill(u.color).frame(width: 24, height: 8)
                        }
                    }
                    .accessibilityHidden(true)
                    .padding(.top, 56)

                    Text("What's New")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .padding(.top, 24)
                    Text("in NYC Parking \(whatsNew.version)")
                        .font(.system(size: 17, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                    VStack(alignment: .leading, spacing: 26) {
                        ForEach(whatsNew.items) { item in
                            row(item)
                        }
                    }
                    .padding(.top, 40)
                    .frame(maxWidth: 420)
                }
                .padding(.horizontal, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)

            Button(action: onContinue) {
                Text("Continue")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(Color.blue, in: Capsule())
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 12)
        }
        .background(Color(red: 0.07, green: 0.075, blue: 0.095).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func row(_ item: WhatsNew.Item) -> some View {
        HStack(alignment: .top, spacing: 16) {
            item.image
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Color.blue)
                .frame(width: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                Text(item.detail)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    WhatsNewView(whatsNew: WhatsNew.releases[0]) { }
}
