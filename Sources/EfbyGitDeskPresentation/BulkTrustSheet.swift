import SwiftUI
import EfbyGitDeskDomain

struct BulkTrustSheet: View {
    let repositories: [Repository]
    @Bindable var model: DeskModel
    @Environment(\.dismiss) private var dismiss

    @State private var excluded: Set<String> = []
    private var selected: [Repository] { repositories.filter { !excluded.contains($0.id) } }
    private var pendingCheckoutCount: Int { selected.filter(\.pendingCheckout).count }
    private var volumeReview: Bool { repositories.allSatisfy { $0.needsVolumeReview == true } }

    var body: some View {
        Group {
            if let progress = model.trustProgress {
                BulkRepositoryProgressSheet(progress: progress) { model.cancelOperation() }
            } else {
                confirmation
            }
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(volumeReview ? "Revisar confianza anterior" : "Confiar en todos").font(.title2.bold())
            if volumeReview {
                Text("Cambió el número de disco que guardaba la versión anterior. Confirma una vez los proyectos que reconoces. La aplicación usará el identificador estable del volumen.")
            }
            Text("Desmarca los proyectos que quieras dejar en modo de inspección. Se verificará cada identidad antes de habilitar las operaciones.")
            Label("Git puede ejecutar hooks, filtros y auxiliares configurados. El terminal tendrá tus permisos en estos repositorios.", systemImage: "exclamationmark.shield")
                .foregroundStyle(.orange)
            if pendingCheckoutCount > 0 {
                Text("\(pendingCheckoutCount) clones pendientes intentarán materializar sus archivos después de recibir confianza.")
                    .foregroundStyle(.orange)
            }
            List(repositories) { repository in
                Toggle(isOn: Binding(get: { !excluded.contains(repository.id) }, set: { enabled in
                    if enabled { excluded.remove(repository.id) } else { excluded.insert(repository.id) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repository.name).font(.body.weight(.medium))
                        Text(repository.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.toggleStyle(.checkbox)
            }
            HStack {
                Button("Cancelar", role: .cancel) { dismiss() }
                Spacer()
                Button(selected.count == 1 ? "Confiar en 1 repositorio" : "Confiar en \(selected.count) repositorios") {
                    model.trustReviewed(selected)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 420)
    }
}
