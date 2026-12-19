import Foundation
import SwiftUI

struct FieldNoteView: View {
    private var note: String {
        guard let url = Bundle.main.url(forResource: "FirstNote", withExtension: "txt"),
              let note = try? String(contentsOf: url, encoding: .utf8) else {
            return "No field note is available."
        }
        return note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                Label(note, systemImage: "leaf")
                    .font(.title3)
                    .foregroundStyle(Color(.pocketInk))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Field Notes")
        }
    }
}
