import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(JobQueue.self) private var queue
    @State private var isTargeted = false

    var body: some View {
        Group {
            if queue.jobs.isEmpty {
                emptyState
            } else {
                jobList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let accepted = urls.filter(JobQueue.accepts)
            queue.add(accepted)
            return !accepted.isEmpty
        } isTargeted: { isTargeted = $0 }
        .toolbar {
            ToolbarItem {
                Button { openFiles() } label: { Label("Open…", systemImage: "plus") }
                    .help("Choose files to level")
            }
            if queue.hasFinished {
                ToolbarItem {
                    Button { queue.clearFinished() } label: { Label("Clear Finished", systemImage: "xmark.circle") }
                        .help("Remove finished items from the list")
                }
            }
        }
        .navigationTitle("Leveler")
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.magnifyingglass")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Text("Drop a video or audio file")
                .font(.title2.weight(.semibold))
            Text("The audio is auto-leveled and saved as a new file ending in “leveled”.\nVideo stays untouched.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Choose Files…") { openFiles() }
                .controlSize(.large)
                .padding(.top, 6)
            Text("MP4 · MOV · WAV · M4A · MP3 · AIFF")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(40)
    }

    private var jobList: some View {
        List {
            ForEach(queue.jobs) { job in
                JobRow(job: job)
                    .contextMenu {
                        if job.state == .finished, let url = job.report?.outputURL {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([url] + (job.report?.audioSidecarURL.map { [$0] } ?? []))
                            }
                            Button("Open") { NSWorkspace.shared.open(url) }
                            Divider()
                        }
                        Button(job.isActive ? "Cancel" : "Remove", role: .destructive) { queue.remove(job) }
                    }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            Text("Drop more files anywhere in this window")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.bar)
        }
    }

    private func openFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = JobQueue.acceptedTypes
        panel.message = "Choose video or audio files to level."
        if panel.runModal() == .OK {
            queue.add(panel.urls)
        }
    }
}

struct JobRow: View {
    @Environment(JobQueue.self) private var queue
    let job: LevelingJob

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: job.sourceURL.path))
                .resizable()
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.fileName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch job.state {
                case .running:
                    ProgressView(value: job.progress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                    Text(job.statusText).font(.caption).foregroundStyle(.secondary)
                case .failed:
                    Text(job.statusText).font(.caption).foregroundStyle(.red).lineLimit(2)
                case .finished:
                    Text(job.statusText).font(.caption).foregroundStyle(.secondary)
                    if let r = job.report {
                        Text(detail(for: r)).font(.caption2).foregroundStyle(.tertiary)
                    }
                default:
                    Text(job.statusText).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            trailingControl
        }
        .padding(.vertical, 6)
    }

    private func detail(for r: LevelingReport) -> String {
        var text = String(format: "gain %+.1f to %+.1f dB · limiter %.1f dB · %@",
                          r.minGain, r.maxGain, r.limiterGainReduction, r.outputURL.lastPathComponent)
        if let wav = r.audioSidecarURL { text += " + \(wav.lastPathComponent)" }
        if r.clicksRemoved > 0 { text += " · \(r.clicksRemoved) click\(r.clicksRemoved == 1 ? "" : "s")" }
        if r.breathsReduced > 0 { text += " · \(r.breathsReduced) breath\(r.breathsReduced == 1 ? "" : "s")" }
        if r.isAudition { text += " · audition only" }
        return text
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch job.state {
        case .finished:
            if let url = job.report?.outputURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "magnifyingglass.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .help("Show in Finder")
            }
        case .running, .waiting:
            Button { job.cancel() } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .help("Cancel")
        case .failed, .cancelled:
            Button { queue.remove(job) } label: {
                Image(systemName: "trash.circle.fill").font(.title3).symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
    }
}

#Preview {
    ContentView().environment(JobQueue())
}
