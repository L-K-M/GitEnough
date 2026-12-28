/// The selected row in the Changes tab.
///
/// A partially staged path appears in both sections. Its side is part of the
/// identity because the two rows intentionally request different patches.
public struct ChangeSelection: Equatable {
    public let file: FileChange
    public let isStaged: Bool

    /// Follows a file between sections and across reported renames, preserving
    /// the chosen side while both exist. Clears a path that disappeared.
    public func updated(for status: RepoStatus) -> ChangeSelection? {
        // A rename can leave a new, untracked file at the old path.
        // Follow the tracked file, but respect a selection of the replacement.
        func movesSelection(_ change: FileChange) -> Bool {
            change.isRename && change.originalPath == file.path
        }
        let staged = status.staged.first { $0.path == file.path }
        let unstaged = status.unstaged.first { $0.path == file.path }
        if !file.isUntracked, staged == nil, unstaged == nil || unstaged?.isUntracked == true,
           let moved = status.staged.first(where: movesSelection) ?? status.unstaged.first(where: movesSelection) {
            let showStaged = moved.isStaged && (isStaged || !moved.hasUnstaged)
            return ChangeSelection(file: moved, isStaged: showStaged)
        }

        switch (staged, unstaged) {
        case (nil, nil):
            return nil
        case (nil, let unstaged?):
            return ChangeSelection(file: unstaged, isStaged: false)
        case (let staged?, nil):
            return ChangeSelection(file: staged, isStaged: true)
        case (let staged?, let unstaged?):
            return ChangeSelection(file: isStaged ? staged : unstaged,
                                   isStaged: isStaged)
        }
    }
}
