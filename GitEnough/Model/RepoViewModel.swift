import Foundation
#if canImport(FoundationNetworking)
// URLSession lives in a separate module in swift-corelibs-foundation.
import FoundationNetworking
#endif

/// All state and operations for one open repository.
///
/// Every git command runs on a single serial background queue (`queue`), so ops
/// can never interleave and fight over the index lock. Mutating operations follow
/// one pattern (`perform`): run the command, take a fresh snapshot of status /
/// branches / history on the same queue, then apply everything to the @Published
/// properties in one hop to the main thread.
public final class RepoViewModel: ObservableObject, Identifiable {

    public let repo: Repository
    public var id: String { repo.id }

    public let client: GitClient
    public let queue: DispatchQueue
    private var watcher: RepoWatcher?
    /// How many commits a snapshot loads. **Owned by `queue`**: it is read by
    /// `collectSnapshot`, which runs there, and the watcher can call that
    /// directly on the queue — so a main-thread write from `loadMoreHistory`
    /// was an unsynchronized race against every poll tick. Seeded in `init`,
    /// before any queue work exists to read it.
    private var historyLimit: Int
    /// `canLoadMoreHistory`'s queue-side copy, for the same reason: a
    /// history-less refresh must carry the last answer forward, and the only
    /// value it may read to do that is one this queue owns.
    ///
    /// It never leaves the queue. The answer reaches the UI inside the
    /// `Snapshot`, which `apply` publishes on main — reading this property
    /// from there would be the same race in the other direction.
    private var queueCanLoadMore = false
    private var operationGate = RepoOperationGate()

    /// Called on the main thread after each applied snapshot, so the sidebar
    /// summary (branch, dirty dot, ahead/behind) tracks repo operations live
    /// instead of only updating on app activation. Set by AppState.
    public var onStatusChange: ((RepoSummary) -> Void)?

    private let queueKey = DispatchSpecificKey<UInt8>()

    public static let historyPageSize = 300
    private static let rebaseCommitRefusal =
        "Can't commit while resolving a rebase. Use git rebase --continue, --skip, or --abort."

    // MARK: - Published state

    @Published public private(set) var status: RepoStatus = .empty
    @Published public private(set) var branches: [Branch] = []
    @Published public private(set) var remotes: [Remote] = []
    @Published public private(set) var commits: [Commit] = []
    @Published public private(set) var layout: GraphLayout = .empty
    @Published public private(set) var stash: [StashEntry] = []
    @Published public private(set) var mergeState = MergeState(operation: nil, operationLabel: nil,
                                                        conflictedFiles: [])
    @Published public private(set) var canLoadMoreHistory = false
    /// Hashes `git push` would send (HEAD ahead of its upstream). History rows
    /// on these hashes draw a hollow graph dot. Empty without an upstream.
    @Published public private(set) var unpushedHashes: Set<String> = []

    @Published public private(set) var isBusy = false
    @Published public private(set) var activity: String?
    @Published public var errorMessage: String?

    /// Rolling log of the git commands this repo has run (newest last). Powers
    /// the status-bar "what is it doing" readout and the activity popover.
    public let activityLog = GitActivityLog()
    @Published public private(set) var activityEntries: [GitActivityLog.Entry] = []

    /// The git commands running right now — usually zero or one (the queue is
    /// serial), but a merge tool runs off-queue and can overlap with repo ops.
    public var runningActivityEntries: [GitActivityLog.Entry] {
        activityEntries.filter { $0.isRunning }
    }

    /// Non-blocking indicator while an external merge tool is open. Unlike
    /// `isBusy` this never occupies the serial repo queue: the tool can stay open
    /// as long as the user needs, and Ours/Theirs/Mark Resolved keep working.
    @Published public private(set) var mergeToolActivity: String?

    /// Commit detail pane.
    @Published public private(set) var selectedCommitDetail: CommitDetail?
    @Published public private(set) var selectedCommitFileDiff: String = ""
    @Published public private(set) var isLoadingCommitFileDiff = false
    /// True when loading the selected commit's detail failed (`git show`
    /// errored — object rewritten or garbage-collected, corrupt repo). The
    /// detail pane shows an error state instead of the eternal spinner it
    /// used to display when the load could never succeed.
    @Published public private(set) var selectedCommitDetailFailed = false
    /// The failed load's actual error text (git's stderr), shown in the error
    /// pane so the user sees the real cause instead of a guessed one. Nil when
    /// git succeeded but the output didn't parse.
    @Published public private(set) var selectedCommitDetailErrorMessage: String?

    /// Changes pane: the diff of the currently selected worktree file.
    @Published public private(set) var selectedFileDiff: String = ""
    @Published public private(set) var isLoadingDiff = false

    /// Commit box. The draft persists per repository (UserDefaults) so an app
    /// restart doesn't eat a half-written message; a successful commit clears
    /// it through the existing onSuccess hook. UserDefaults keeps values in
    /// memory and flushes asynchronously, so the per-keystroke write is cheap.
    ///
    /// One observer, two jobs — persistence and AI-generation invalidation.
    /// Swift allows a single `didSet`, so dropping either half here silently
    /// loses that feature: the draft would stop surviving relaunch, or a late
    /// AI response would overwrite what the user has since typed. The
    /// init-time restore deliberately writes through `_draftCommitMessage`
    /// so it does not run this observer — restoring a draft is not typing.
    @Published public var draftCommitMessage: String = "" {
        didSet {
            guard draftCommitMessage != oldValue else { return }
            let key = Self.commitDraftKey(for: repo.path)
            if draftCommitMessage.isEmpty {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(draftCommitMessage, forKey: key)
            }
            draftCommitMessageRevision &+= 1
            // The editor deliberately remains usable while the request is in
            // flight. Typing means that response no longer owns the field.
            invalidateCommitMessageGeneration()
        }
    }

    /// Injected so draft persistence is testable against an isolated suite;
    /// production call sites use `.standard`.
    private let defaults: UserDefaults

    @Published public var amendLastCommit = false
    @Published public private(set) var isGeneratingMessage = false
    @Published public var messageGenerationError: String?

    private var nextMessageGenerationToken: UInt64 = 0
    private var activeMessageGenerationToken: UInt64?
    private var draftCommitMessageRevision: UInt64 = 0
    private var stagedContentRevision: UInt64 = 0

    /// True when amending would rewrite a commit the upstream already has
    /// (upstream set, nothing ahead → HEAD is reachable from upstream) —
    /// i.e. when the UI should warn and confirm before committing.
    public var amendWouldRewritePushedCommit: Bool {
        amendLastCommit && status.upstream != nil && status.ahead == 0
    }

    /// UserDefaults key for a repository's persisted commit-box draft.
    private static func commitDraftKey(for path: String) -> String {
        "commitDraft." + path
    }

    /// Clears a repository's persisted commit-box draft. Called when the repo
    /// is removed from the sidebar, so keys can't orphan — and a repo removed
    /// and later re-added starts with a clean box instead of a stale draft.
    public static func removePersistedDraft(for path: String,
                                     in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: commitDraftKey(for: path))
    }

    public init(repo: Repository, historyLimit: Int = RepoViewModel.historyPageSize,
         defaults: UserDefaults = .standard) {
        self.repo = repo
        self.client = GitClient(worktree: repo.url)
        self.queue = RepositoryOperationQueues.shared.queue(for: repo)
        self.historyLimit = historyLimit
        self.defaults = defaults
        // Restore via the backing storage: a plain assignment could re-run
        // didSet and re-persist what was just loaded.
        _draftCommitMessage = Published(initialValue:
            defaults.string(forKey: Self.commitDraftKey(for: repo.path)) ?? "")
        self.queue.setSpecific(key: queueKey, value: 1)
        client.activityLog = activityLog
        activityLog.onChange = { [weak self] entries in
            DispatchQueue.main.async { self?.activityEntries = entries }
        }
        // Warm the `--force-if-includes` probe off the main thread. It is a
        // `static let`, so the first touch runs `git --version`, and without
        // this the first touch is a view body reading `forcePushResolution`.
        //
        // A global queue, not `queue`. The repo queue is serial and exists to
        // order *this repository's* git operations; `git --version` is not one
        // of them — it takes no `-C` and has no relationship to repo state, so
        // AGENTS.md's serial-access rule does not reach it. Putting it there
        // only bought a choice between two bad orderings: ahead of the initial
        // status load, delaying first paint by a subprocess, or behind it and
        // therefore finishing right around when the first body reads the
        // property — precisely the stall being avoided.
        //
        // Best effort either way, not an ordering guarantee. If a body wins the
        // race it blocks on `swift_once` for one `git --version`: bounded and
        // one-time, not a hang. Closing it properly means a stored,
        // asynchronously-populated property, or warming once at launch before
        // any window renders; recorded rather than guessed at. `swift_once`
        // does make this exactly one probe however many repos open at once.
        DispatchQueue.global(qos: .utility).async { _ = GitClient.supportsForceIfIncludes }
    }

    deinit {
        watcher = nil // cancels the timer
    }

    // MARK: - Lifecycle

    /// Starts watching the repo and performs the initial load. Idempotent.
    public func start() {
        guard watcher == nil else { return }
        refresh(includeHistory: true)
        queue.async { [weak self] in
            guard let self, let gitDir = self.client.gitDir() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.watcher = RepoWatcher(gitDir: gitDir, worktree: self.repo.url,
                                           queue: self.queue) { [weak self] in
                    self?.collectAndApply(includeHistory: true)
                }
            }
        }
    }

    // MARK: - Snapshot loading

    private struct Snapshot {
        public let status: RepoStatus
        public let branches: [Branch]
        public let remotes: [Remote]
        public let stash: [StashEntry]
        public let mergeState: MergeState
        public let commits: [Commit]?
        public let layout: GraphLayout?
        public let canLoadMore: Bool
        /// Only collected with history (nil otherwise): staging-type refreshes
        /// can't change what's unpushed, and every push/commit/fetch refresh
        /// includes history.
        public let unpushed: Set<String>?
    }

    /// Must be called on `queue`.
    private func collectSnapshot(includeHistory: Bool) -> Snapshot {
        dispatchPrecondition(condition: .onQueue(queue))
        let status = (try? client.status()) ?? .empty
        let branches = (try? client.branches()) ?? []
        let remotes = (try? client.remotes()) ?? []
        let stash = (try? client.stashList()) ?? []
        let operation = client.inProgressOperation()
        let isEditingRebaseCommit = operation == .rebase && client.isEditingRebaseCommit()
        var operationLabel: String?
        if let operation { operationLabel = client.operationLabel(for: operation) }
        let mergeState = MergeState(
            operation: operation,
            operationLabel: operationLabel,
            conflictedFiles: (try? client.conflictedPaths()) ?? [],
            isEditingRebaseCommit: isEditingRebaseCommit,
            rebaseSkipTarget: operation == .rebase && !isEditingRebaseCommit
                ? client.rebaseSkipTarget(headHash: status.headHash) : nil
        )
        var commits: [Commit]?
        var layout: GraphLayout?
        var unpushed: Set<String>?
        // The queue's own copy, not the published one: a history-less refresh
        // has to carry the last answer forward, and reading the main thread's
        // property to do it was both a cross-thread read and a value another
        // snapshot could already have moved on from.
        var canLoadMore = queueCanLoadMore
        if includeHistory {
            // Load one extra commit to know whether "Load more" should be offered.
            let loaded = (try? client.log(limit: historyLimit + 1)) ?? []
            canLoadMore = loaded.count > historyLimit
            queueCanLoadMore = canLoadMore
            let trimmed = Array(loaded.prefix(historyLimit))
            commits = trimmed
            layout = GraphLayout.layout(commits: trimmed)
            unpushed = (try? client.unpushedCommitHashes()) ?? []
        }
        return Snapshot(status: status, branches: branches, remotes: remotes, stash: stash,
                        mergeState: mergeState, commits: commits, layout: layout,
                        canLoadMore: canLoadMore, unpushed: unpushed)
    }

    /// Must be called on the main thread.
    private func apply(_ snapshot: Snapshot) {
        if status.staged != snapshot.status.staged {
            stagedContentRevision &+= 1
            invalidateCommitMessageGeneration()
        }
        status = snapshot.status
        branches = snapshot.branches
        remotes = snapshot.remotes
        stash = snapshot.stash
        mergeState = snapshot.mergeState
        canLoadMoreHistory = snapshot.canLoadMore
        if let commits = snapshot.commits { self.commits = commits }
        if let layout = snapshot.layout { self.layout = layout }
        if let unpushed = snapshot.unpushed { self.unpushedHashes = unpushed }
        // Nothing to amend on an unborn HEAD — and a stale true must not
        // survive the orphan's first commit either (it would silently amend
        // the commit just made). commit() guards independently; this clears
        // the flag regardless of which tab is mounted.
        if snapshot.status.isUnborn, amendLastCommit { amendLastCommit = false }
        onStatusChange?(RepoSummary(status: snapshot.status, remotes: snapshot.remotes))
    }

    /// Runs a snapshot load on the queue and applies it on main.
    /// `beforeCollect` runs on the queue immediately before the snapshot, for
    /// a caller that has to change queue-owned state and have *this* snapshot
    /// see it — `loadMoreHistory` growing the page. It is a parameter rather
    /// than something the caller does itself so there stays one collect-then-
    /// apply pipeline: a second copy would silently miss whatever guard this
    /// one grows next.
    private func collectAndApply(includeHistory: Bool,
                                 beforeCollect: (() -> Void)? = nil) {
        // Already on the queue when invoked from the watcher; hop if needed.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            beforeCollect?()
            let snapshot = collectSnapshot(includeHistory: includeHistory)
            DispatchQueue.main.async { self.apply(snapshot) }
        } else {
            queue.async {
                beforeCollect?()
                let snapshot = self.collectSnapshot(includeHistory: includeHistory)
                DispatchQueue.main.async { self.apply(snapshot) }
            }
        }
    }

    /// Manual / external-trigger refresh (⌘R, window activation, watcher).
    public func refresh(includeHistory: Bool = true) {
        collectAndApply(includeHistory: includeHistory)
    }

    /// Grows the loaded page and reloads it.
    ///
    /// The increment happens **on the repo queue**, not here, because
    /// `historyLimit` belongs to that queue — see its declaration. Doing it on
    /// main would be the write half of the race the ownership split closes, and
    /// it would also let a snapshot already in flight finish against the old
    /// limit and re-trim the list the click was meant to grow.
    public func loadMoreHistory() {
        collectAndApply(includeHistory: true) {
            self.historyLimit += Self.historyPageSize
        }
    }

    // MARK: - Mutating operations

    /// Runs `work` on the serial queue, then refreshes and applies a snapshot.
    /// `onSuccess` runs on main only when `work` didn't throw (used e.g. to clear
    /// the commit box only after a successful commit).
    private func perform(_ activity: String,
                         includeHistory: Bool = true,
                         invalidatesMessageGeneration: Bool = true,
                         onSuccess: (() -> Void)? = nil,
                         _ work: @escaping (GitClient) throws -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let operationID = operationGate.begin() else { return }
        // Invalidate at intent time, not after the queued git command finishes:
        // an already-returned AI callback must not win the race with a click on
        // Commit, Stage, Checkout, or another operation that can replace HEAD or
        // the index. Deliberately *after* the gate: an operation the gate turned
        // away never runs, so it must not cancel a generation either.
        if invalidatesMessageGeneration {
            invalidateCommitMessageGeneration()
        }
        isBusy = true
        self.activity = activity
        errorMessage = nil
        queue.async {
            var caught: Error?
            do {
                try work(self.client)
            } catch {
                caught = error
            }
            let snapshot = self.collectSnapshot(includeHistory: includeHistory)
            // We just snapshotted the aftermath of our own command — without
            // re-baselining, the watcher would see our command's .git writes
            // on its next tick and run the same full snapshot a second time.
            self.watcher?.restamp()
            DispatchQueue.main.async {
                guard self.operationGate.finish(operationID) else { return }
                self.apply(snapshot)
                self.isBusy = false
                self.activity = nil
                if let caught {
                    self.errorMessage = caught.localizedDescription
                } else {
                    onSuccess?()
                }
            }
        }
    }

    // MARK: Network

    public func fetch() {
        perform("Fetching…", invalidatesMessageGeneration: false) { try $0.fetch() }
    }

    /// Pulls into the current branch. Guarded: without an upstream there is
    /// nothing to pull from — the toolbar already disables its Pull button in
    /// that state, but the Repository menu (⇧⌘L) reaches this method from any
    /// repo state, and a raw `git pull` would only surface git's
    /// "no tracking information" error. A plain-language message names the fix
    /// (publish the branch) instead.
    public func pull(rebase: Bool) {
        guard status.upstream != nil else {
            errorMessage = remotes.isEmpty
                ? "Can't pull: this repository has no remotes configured. Add a remote first."
                : "Can't pull: the current branch has no upstream branch to pull from. Publish it first, or check out a branch that tracks a remote."
            return
        }
        perform(rebase ? "Pulling (rebase)…" : "Pulling…") { try $0.pull(rebase: rebase) }
    }

    /// The outcome of asking "can this branch be force pushed right now?" —
    /// carrying either the command or a sentence saying why not.
    public enum ForcePushResolution {
        case command(GitClient.PushCommand)
        case refused(String)
    }

    /// Whether a force push is possible right now, and the command it would run.
    ///
    /// The *decision* is not made here — `PushCapability.forcePushTarget` owns
    /// it, so that `allowsForcePush` and this cannot disagree about the one
    /// action in this app that destroys someone else's work. What is left here
    /// is the part that needs a `GitClient`: turning the allowed refs into the
    /// argv, which is deliberately not done in the pure decision type.
    ///
    /// The single force-push surface the view uses. It was three — this plus a
    /// `forcePushCommand` for the menu's `.disabled` and a `forcePushRefusal`
    /// for its `.help` — and both extras existed to serve a disabled menu item
    /// that could not explain itself. The item is no longer disabled, so the
    /// refusal reaches the user through the same error banner every other
    /// refused operation uses, and there is one surface again.
    public var forcePushResolution: ForcePushResolution {
        switch pushCapability.forcePushTarget {
        case .allowed(let remote, let local, let remoteBranch):
            return .command(GitClient.forcePushArguments(
                remote: remote, localBranch: local, remoteBranch: remoteBranch))
        case .refused(let reason):
            return .refused(reason)
        }
    }

    /// Force push with lease. The UI gates this behind an explicit
    /// confirmation dialog — it rewrites the remote branch.
    ///
    /// The capability is re-resolved here (through `forcePushResolution`)
    /// rather than trusted from the click: force-pushing is the one action
    /// where sending a stale refspec would rewrite the wrong branch, and only
    /// `.push` has an upstream this app is certain enough about to overwrite.
    ///
    /// Re-resolving alone is not enough, which is why `confirming` exists. The
    /// dialog renders its command when it opens; this runs at tap. A refresh
    /// landing in between — the watcher fires every 2.5 s — can re-point the
    /// branch's upstream, and the user would then confirm one refspec and
    /// force-push another. So the caller passes back the command it *showed*,
    /// and a mismatch refuses rather than proceeding. Narrow window, but this is
    /// the one action in the app that destroys work, and "the command shown and
    /// the command run cannot drift apart" is the whole claim being made.
    ///
    /// Required, not defaulted: with `= nil` a future caller — a keyboard
    /// shortcut, a context menu — force-pushes with no staleness check at all
    /// and the compiler says nothing. The parameter being mandatory is what
    /// makes the guarantee one rather than a convention.
    public func forcePush(confirming shown: GitClient.PushCommand) {
        let command: GitClient.PushCommand
        switch forcePushResolution {
        case .command(let resolved):
            command = resolved
        case .refused(let reason):
            errorMessage = reason
            return
        }
        if shown != command {
            errorMessage = "The force push changed while the confirmation was open, so the command shown is no longer the one that would run. Open Force Push again to review it."
            return
        }
        perform("Force pushing…", invalidatesMessageGeneration: false) {
            try $0.push(command)
        }
    }

    /// The current Push button/menu state, resolved from one central, pure
    /// decision so presentation and execution cannot drift apart. It also
    /// picks the publish remote, which is why there is no separate
    /// `publishRemoteName` any more.
    public var pushCapability: PushCapability {
        PushCapability.resolve(status: status, remotes: remotes)
    }

    /// Whether the Push/Publish surfaces should be enabled. `pushCapability`
    /// answers "what would this button do", which is about repository *shape*
    /// (upstream, remotes, detached/unborn HEAD); this adds the two liveness
    /// guards that shape can't express — a busy queue and an in-progress
    /// sequencer operation, where push dies on "not currently on a branch".
    public var canPushOrPublish: Bool {
        pushCapability.isAvailable && !isBusy && !mergeState.isInProgress
    }

    /// The Push action's single entry point, shared by the toolbar and the
    /// Repository menu (⇧⌘P). The capability is resolved again at click time:
    /// even a stale menu item cannot push from detached/unborn HEAD or without
    /// a remote, and the error explains the next useful step.
    public func pushOrPublish() {
        switch pushCapability {
        // A guessed remote pushes exactly like a known one: the refspec is
        // fully qualified either way, and a plain push to the wrong ref of two
        // readings is recoverable. Only `forcePush` withholds.
        case .push(let remote, let local, let remoteBranch),
             .pushToGuessedRemote(let remote, let local, let remoteBranch):
            // The remote is named because it may have been *guessed*: with two
            // configured remotes that both read the upstream, the tie-break
            // picks one and nothing else on screen says which. Force push is
            // withheld for that uncertainty; a plain push is allowed and
            // recoverable, so the least this can do is say where it went.
            perform("Pushing to \(remote)…", invalidatesMessageGeneration: false) {
                try $0.push(remote: remote, localBranch: local, remoteBranch: remoteBranch,
                            setUpstream: false)
            }
        case .publish(let remote, let branch):
            perform("Publishing branch…", invalidatesMessageGeneration: false) {
                try $0.push(remote: remote, localBranch: branch, remoteBranch: branch,
                            setUpstream: true)
            }
        case .unavailable(let reason):
            errorMessage = reason.message
        }
    }

    /// Pull's enablement. Push/Publish go through `canPushOrPublish` instead —
    /// `PushCapability` already models their shape — but Pull has no such
    /// capability type, so it keeps this explicit form. Pull needs an upstream,
    /// a remote, a quiet queue, and no in-progress sequencer operation (it
    /// would otherwise die on "You have not concluded your merge").
    public var canPull: Bool {
        !isBusy && !remotes.isEmpty && status.upstream != nil && !mergeState.isInProgress
    }

    // MARK: Pull request

    /// True while the forge is being asked whether the current branch has an
    /// open pull request (drives the toolbar button's busy state).
    @Published public private(set) var isResolvingPullRequest = false

    /// Opens the current branch's pull request on the forge website (GitHub,
    /// GitLab, Forgejo/Gitea): the PR itself when one is open for the branch,
    /// else the forge's "create a pull request" page. The lookup is an
    /// unauthenticated best-effort API call; when it can't tell — private repo,
    /// offline, unknown forge — the create page is opened, which shows an
    /// "already has a pull request" banner once the browser is signed in.
    public func openPullRequest() {
        guard !isResolvingPullRequest else { return }
        if status.isUnborn {
            errorMessage = "Can't open a pull request: this repository has no commits yet."
            return
        }
        guard let branch = status.head else {
            errorMessage = "Can't open a pull request: HEAD is detached — check out a branch first."
            return
        }
        guard let remote = preferredRemote else {
            errorMessage = "Can't open a pull request: the repository has no remotes."
            return
        }
        // A branch that isn't on the remote yet has no PR to find and no
        // compare to run — the forge would only show a dead "nothing to
        // compare" page. No upstream tracking and no matching remote branch
        // is a reliable "never pushed" signal; the Publish button is nearby.
        if status.upstream == nil,
           !branches.contains(where: { $0.isRemote && $0.name == "\(remote.name)/\(branch)" }) {
            errorMessage = "“\(branch)” isn't on \(remote.name) yet — publish the branch first, then open its pull request."
            return
        }
        guard let forge = ForgeRepo.parse(remoteURL: remote.url) else {
            errorMessage = "The remote “\(remote.name)” (\(remote.url)) doesn't point at a forge website, so there is no pull-request page to open."
            return
        }
        isResolvingPullRequest = true
        errorMessage = nil
        // The remote's default branch (the PR base) comes from git, so it goes
        // through the serial queue like every other git read; the network
        // lookup runs off it — only URLSession, no process to block on.
        let fallbackBase = branches.contains { $0.isRemote && $0.name == "\(remote.name)/master" }
            ? "master" : "main"
        queue.async { [weak self, status, branches, remotes] in
            let base = self?.client.remoteDefaultBranch(remote: remote.name) ?? fallbackBase
            let head = Self.pullRequestHead(branch: branch, upstream: status.upstream, base: base,
                                            remote: remote, branches: branches, remotes: remotes)
            Task { [weak self] in
                let resolution = await PullRequestFinder.shared
                    .resolvePullRequest(for: forge, headBranch: head)
                let url = resolution.pullRequest?.url
                    ?? resolution.forge.newPullRequestURL(base: base, head: head)
                await MainActor.run { [weak self] in
                    self?.isResolvingPullRequest = false
                    Platform.open(url)
                }
            }
        }
    }

    /// The name on `remote` of the branch that a pull request is for.
    ///
    /// Usually that is the local name. But `topic` can also be pushed as
    /// `origin/feature`, and only the upstream knows that. An upstream that is the
    /// base doesn't count: a new branch follows the one it was created from.
    static func pullRequestHead(branch: String, upstream: String?, base: String, remote: Remote,
                                branches: [Branch], remotes: [Remote]) -> String {
        guard !branches.contains(where: { $0.isRemote && $0.name == "\(remote.name)/\(branch)" }),
              let pushed = Remote.split(upstream: upstream, among: remotes, localBranch: branch)?.branch,
              pushed != base else { return branch }
        return pushed
    }

    /// The remote the app actually works against: the branch's upstream remote
    /// when one is configured, else "origin", else the first configured remote.
    /// Shown in the status bar — it's the remote fetch/pull/push/PR target, so
    /// it must match what those buttons do (a first-configured remote can be a
    /// fork nobody pushes to) — and used for pull-request resolution.
    public var preferredRemote: Remote? {
        Self.preferredRemote(upstream: status.upstream, remotes: remotes)
    }

    /// Pure form of the property above: testable without a repo. The match
    /// itself lives in `Remote.preferred`, which compares against the longest
    /// *configured* remote name rather than splitting at the first slash —
    /// remote names may themselves contain slashes ("team/fork"), so a split
    /// would attribute "team/fork/topic" to a remote named "team".
    public static func preferredRemote(upstream: String?, remotes: [Remote]) -> Remote? {
        Remote.preferred(for: upstream, among: remotes)
    }

    // MARK: Branches

    public func checkout(branch: Branch) {
        if branch.isRemote {
            guard let local = branch.localNameForRemote else { return }
            perform("Checking out \(local)…") {
                try $0.checkoutTracking(remoteBranch: branch.refName, localName: local)
            }
        } else {
            guard !branch.isHead else { return }
            perform("Checking out \(branch.name)…") { try $0.checkout(branch: branch.name) }
        }
    }

    public func createBranch(named name: String, at startPoint: String? = nil, checkout: Bool) {
        perform("Creating branch \(name)…", invalidatesMessageGeneration: checkout) {
            try $0.createBranch(name, at: startPoint, checkout: checkout)
        }
    }

    public func deleteBranch(_ branch: Branch, force: Bool) {
        perform("Deleting \(branch.name)…", invalidatesMessageGeneration: false) {
            try $0.deleteBranch(branch.name, force: force)
        }
    }

    /// Deletes a branch on its remote (push --delete) — the counterpart to
    /// local deletion for stale published branches.
    public func deleteRemoteBranch(_ branch: Branch) {
        guard branch.isRemote else { return }
        perform("Deleting \(branch.name)…") { try $0.deleteRemoteBranch(branch.name) }
    }

    /// Merges `branch` into the current one. The merge target is the canonical
    /// `refName`, not the short name: a branch and a tag can share a short
    /// name, and only the full ref names the branch unambiguously.
    public func merge(branch: Branch, squash: Bool = false, noFastForward: Bool = false) {
        let verb = squash ? "Squash merging" : "Merging"
        perform("\(verb) \(branch.name)…") {
            try $0.merge(branch.refName, squash: squash, noFastForward: noFastForward)
        }
    }

    public func renameBranch(_ branch: Branch, to newName: String) {
        perform("Renaming branch…") { try $0.renameBranch(old: branch.name, new: newName) }
    }

    // MARK: Merge / conflicts

    /// Continues whichever sequencer operation is in progress (merge commit,
    /// rebase, cherry-pick, or revert) — the banner's primary action.
    public func continueOperation() {
        switch mergeState.operation {
        case nil:
            break
        case .merge:
            perform("Committing merge…") { try $0.mergeContinue() }
        case .rebase:
            perform("Continuing rebase…") { try $0.rebaseContinue() }
        case .cherryPick:
            perform("Continuing cherry-pick…") { try $0.cherryPickContinue() }
        case .revert:
            perform("Continuing revert…") { try $0.revertContinue() }
        }
    }

    func skipRebaseCommit(_ expected: RebaseSkipTarget) {
        perform("Skipping rebase commit…") { client in
            guard client.inProgressOperation() == .rebase,
                  !client.isEditingRebaseCommit(),
                  client.rebaseSkipTarget(headHash: try client.status().headHash) == expected else {
                throw GitError(message: "Can't skip: the rebase changed. Review it and try again.",
                               exitCode: -1)
            }
            try client.rebaseSkip()
        }
    }

    /// Aborts whichever sequencer operation is in progress.
    public func abortOperation() {
        switch mergeState.operation {
        case nil:
            break
        case .merge:
            perform("Aborting merge…") { try $0.mergeAbort() }
        case .rebase:
            perform("Aborting rebase…") { try $0.rebaseAbort() }
        case .cherryPick:
            perform("Aborting cherry-pick…") { try $0.cherryPickAbort() }
        case .revert:
            perform("Aborting revert…") { try $0.revertAbort() }
        }
    }

    /// Opens the external merge tool for one conflicted file. The tool process
    /// (e.g. FileMerge via opendiff) can stay open for minutes, so it must NOT
    /// run on the serial repo queue — a blocking call there would jam every
    /// subsequent repo operation behind it (which is exactly what used to make
    /// Ours/Theirs/Mark Resolved look dead and the spinner spin forever).
    ///
    /// When the tool exits we verify the file ourselves (its exit code / git's
    /// "was it resolved?" prompt are unreliable headless): no conflict markers
    /// left → stage it; markers left → tell the user.
    public func openMergeTool(_ tool: MergeTool, path: String) {
        guard mergeToolActivity == nil else {
            errorMessage = "A merge tool is already open — close it before opening another."
            return
        }
        mergeToolActivity = "Waiting for \(tool.name)…"
        errorMessage = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var caught: Error?
            do {
                try self.client.runMergeTool(tool.gitName, path: path)
            } catch {
                caught = error
            }
            // Verifying and staging go through the serial repo queue like every
            // other mutating operation — concurrent `git add`s could otherwise
            // fight over the index lock.
            self.queue.async {
                var autoResolved = false
                if caught == nil {
                    do {
                        try self.client.markResolved(path: path)
                        autoResolved = true
                    } catch {
                        caught = error
                    }
                }
                let snapshot = self.collectSnapshot(includeHistory: false)
                self.watcher?.restamp()   // see perform(): don't re-snapshot our own staging
                DispatchQueue.main.async {
                    self.apply(snapshot)
                    self.mergeToolActivity = nil
                    if let caught {
                        self.errorMessage = caught.localizedDescription
                    } else if !autoResolved,
                              self.mergeState.conflictedFiles.contains(path) {
                        self.errorMessage = "\(tool.name) closed but \(path) still contains conflict markers — resolve them and choose “Mark Resolved”."
                    }
                }
            }
        }
    }

    public func resolveConflict(path: String, ours: Bool) {
        perform("Resolving conflict…", includeHistory: false) {
            try $0.resolveConflict(path: path, ours: ours)
        }
    }

    /// `git add` a conflicted path the user resolved by hand or in a tool that
    /// didn't stage it.
    public func markResolved(path: String) {
        perform("Marking resolved…", includeHistory: false) {
            try $0.markResolved(path: path)
        }
    }

    // MARK: Staging / commit

    public func stage(_ changes: [FileChange]) {
        perform("Staging…", includeHistory: false) {
            try $0.stage(paths: changes.flatMap(\.affectedPaths))
        }
    }

    public func stageAll() {
        perform("Staging all…", includeHistory: false) { try $0.stageAll() }
    }

    public func unstage(_ changes: [FileChange]) {
        perform("Unstaging…", includeHistory: false) {
            try $0.unstage(paths: changes.flatMap(\.affectedPaths))
        }
    }

    /// Adds an untracked file's path to the repo's root `.gitignore` (creating
    /// the file if needed). A plain file append, not a git command — the
    /// post-op snapshot picks up the change and the row disappears.
    public func ignore(_ change: FileChange) {
        // gitignore doesn't affect tracked files — ignoring one would be a
        // silent no-op, so refuse it here like the UI does.
        guard change.isUntracked else { return }
        perform("Updating .gitignore…", includeHistory: false,
                invalidatesMessageGeneration: false) { client in
            // A broader existing pattern (*.log, build/) already covers it.
            guard !client.isIgnored(path: change.path) else { return }
            let url = client.worktree.appendingPathComponent(".gitignore")
            // Before either branch, because both would write *through* the link.
            try RepoViewModel.requireRegularIgnoreFile(at: url)
            guard FileManager.default.fileExists(atPath: url.path) else {
                // No file yet, so the addition is the whole rule.
                // `nil` is the broken byte-prefix invariant, and empty is "the
                // rule is already covered" — which cannot happen here, because
                // an empty file covers nothing. Both are therefore defects on
                // this branch, and both throw: returning quietly would write
                // nothing, report success, and leave the path unignored on
                // every retry, with no banner to explain it.
                guard let bytes = GitIgnore.appendedBytes(change.path, to: ""),
                      !bytes.isEmpty else {
                    throw GitError(
                        message: "Couldn't build a .gitignore rule for “\(change.path)”. Nothing was written.",
                        exitCode: -1)
                }
                try bytes.write(to: url, options: .atomic)
                return
            }
            // One handle across the read *and* the append, rather than reading
            // the file and then reopening it to write. The separator decision
            // and the duplicate check both come from these bytes, and an
            // external editor appending between a separate read and write would
            // make the separator stale and glue the new rule onto the previous
            // line — the same damage this function fixes for the CR case.
            //
            // Appending through the open file also keeps what an atomic replace
            // would lose: the symlink is followed rather than broken, and
            // permissions and ownership survive.
            //
            // This narrows the window rather than closing it — nothing here
            // holds an advisory lock, so a writer landing between `readToEnd`
            // and `seekToEnd` is still possible. Closing it properly needs
            // `flock`, which .gitignore does not warrant.
            let handle = try FileHandle(forUpdating: url)
            // Closed on every exit: a throwing read, seek or write (disk full,
            // permissions revoked mid-flight) would otherwise leak the
            // descriptor for the life of the process.
            // Backstop for the throwing paths only. Closing is where a delayed
            // write error surfaces on some filesystems, so the success path
            // closes explicitly below and lets that error reach the banner
            // rather than reporting a rule written that may not be on disk.
            var closed = false
            defer { if !closed { try? handle.close() } }
            // Only a genuinely empty file maps to "": non-UTF-8 bytes must
            // throw rather than let the append below treat the file as blank
            // and write a rule that reads as the continuation of a real one.
            // A GitError rather than a raw CocoaError, because this surfaces in
            // the banner and "couldn't be opened because the text encoding is
            // not applicable" does not tell anyone which file or what to do.
            // `readToEnd()` returns nil for "nothing to read", which for a
            // zero-byte .gitignore is the honest answer and must map to "" —
            // throwing here would break ignoring a path in a repository whose
            // .gitignore exists but is empty. A genuine read failure does not
            // arrive as nil: the call is `throws`, so I/O errors are thrown.
            let bytes = try handle.readToEnd() ?? Data()
            guard let existing = String(data: bytes, encoding: .utf8) else {
                throw GitError(
                    message: "\(url.path) isn't valid UTF-8, so GitEnough can't safely append to it. Edit it by hand to ignore \(change.path).",
                    exitCode: -1)
            }
            // The bytes to add, computed once in `GitIgnore` — see
            // `appendedBytes` for why this must not be a Character-count slice.
            // `nil` is the broken invariant, as on the creation branch.
            guard let addition = GitIgnore.appendedBytes(change.path, to: existing) else {
                throw GitError(
                    message: "Couldn't build a .gitignore rule for “\(change.path)”. Nothing was written.",
                    exitCode: -1)
            }
            // Empty means something specific here, and it used to return
            // quietly on the reasoning that appending a duplicate "would not
            // help". That was wrong: gitignore is **last-match-wins**, so
            // appending the rule again after the negation does re-ignore the
            // path. Measured, git 2.43:
            //
            //     /build          →  check-ignore exit 1  (not ignored)
            //     !/build
            //     /build          →  check-ignore exit 0, matched at line 3
            //
            // So the quiet return discarded a click that would have worked.
            // Reaching here at all means `isIgnored` said no while the literal
            // rule is present, which only a later `!` negation produces — a
            // state the user can act on. Saying so beats reporting success and
            // writing nothing; appending automatically is the better answer
            // still, and needs `appending` to stop suppressing the duplicate at
            // this one call site. Recorded rather than reached for here.
            guard !addition.isEmpty else {
                throw GitError(
                    message: "Can't ignore “\(change.path)”: it is already listed in "
                        + ".gitignore, but a later “!” rule un-ignores it. Move the rule "
                        + "below that negation, or remove the negation.",
                    exitCode: -1)
            }
            try handle.seekToEnd()
            try handle.write(contentsOf: addition)
            // Flagged before the call, not after: if `close()` throws, POSIX has
            // already released the descriptor, and the `defer` must not close a
            // number that may since have been handed to something else.
            closed = true
            try handle.close()
        }
    }

    /// Refuses a `.gitignore` that is a symbolic link.
    ///
    /// **Modern git does not read one.** git opens working-tree pattern files
    /// without following symlinks; older versions used a plain `fopen` and did
    /// follow the link, so the refusal is merely conservative there rather than
    /// matching git. Measured on 2.43 below and pinned on 2.43 + 2.55 by CI. The
    /// shape does not matter — an absolute link out of the worktree and a
    /// relative link to a sibling inside it behave identically:
    ///
    ///     $ ln -s shared-ignore .gitignore   # relative, inside the repo
    ///     $ touch shared.txt                 # named by a rule in shared-ignore
    ///     $ git status --porcelain
    ///     warning: unable to access '.gitignore': Too many levels of symbolic links
    ///     ?? shared.txt                      # the rule was NOT applied
    ///     $ rm .gitignore && cp shared-ignore .gitignore
    ///     $ git status --porcelain           # shared.txt now absent: ignored
    ///
    /// So following the link writes the rule into a file git will never consult.
    /// This code used to resolve the whole chain, on the strength of a
    /// "dotfile manager's `.gitignore -> shared-ignore`" use case that the
    /// output above shows does not work with git at all — the premise was
    /// wrong, and every hop of resolution built on it was serving nobody.
    ///
    /// It was also a way for a repository to choose where the app writes. A
    /// clone can ship `.gitignore` as a symlink — mode `120000`, materialised
    /// by checkout, verified end to end — so `.gitignore -> ~/.zshrc` in an
    /// untrusted working copy turned one "Ignore" click into an append to the
    /// user's shell config. Refusing closes that without a containment rule or
    /// a confirmation prompt, because there is no legitimate case on the other
    /// side of the line to weigh against it. See `o-L14` for the broader
    /// untrusted-working-copy question this is one instance of.
    ///
    /// `try?` reads a failure as "not a symlink". An unreadable parent
    /// directory therefore proceeds to the write, which fails on its own with a
    /// real filesystem error — the right direction to be wrong in, since the
    /// alternative is refusing to ignore a file because of a transient stat
    /// failure.
    static func requireRegularIgnoreFile(at url: URL,
                                         fileManager: FileManager = .default) throws {
        // Symlink first, and the order is load-bearing: `fileExists` *follows*
        // links, so `.gitignore -> some-directory` would otherwise be reported
        // as a directory and the user told to fix the wrong thing.
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw GitError(
                message: "Can't ignore this path: “.gitignore” is a symbolic link, and git "
                    + "does not read a symlinked .gitignore — the rule would be written "
                    + "somewhere git never looks. Replace it with a regular file and try again.",
                exitCode: -1)
        }
        // A directory named `.gitignore` is not a symlink and would otherwise
        // sail through to the open, failing with a raw Cocoa "Is a directory" —
        // the one error in this flow with no guidance attached.
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            throw GitError(
                message: "Can't ignore this path: “.gitignore” is a directory, so git "
                    + "can't read ignore rules from it.",
                exitCode: -1)
        }
    }

    /// Tracked paths are restored via git; untracked paths are moved to the Trash
    /// (recoverable, unlike a hard delete).
    public func discard(_ changes: [FileChange]) {
        perform("Discarding changes…", includeHistory: false) { client in
            let tracked = changes.filter { !$0.isUntracked }.flatMap(\.affectedPaths)
            if !tracked.isEmpty { try client.discard(paths: tracked) }
            let untracked = changes.filter(\.isUntracked).map(\.path)
            try TrashMover.move(paths: untracked, from: self.repo.url)
        }
    }

    /// Whether Commit would do anything.
    ///
    /// A view-model property for the same reason `canPull` and
    /// `canPushOrPublish` are: the decision is made once, so two front ends
    /// cannot describe one button differently. They already had — the GTK box
    /// gated Commit on the staged list alone, which offered the button with an
    /// empty message (where `commit()` returns silently), offered it mid-fetch
    /// (where the operation gate turns the click away just as silently), and
    /// withheld it for the one commit that legitimately stages nothing: an
    /// amend that only rewords the last message.
    ///
    /// `allowsManualCommit` is one of the terms rather than a separate check in
    /// each front end: it is the same question, and leaving it out here would
    /// re-open mid-rebase commits on both at once. `conflicted.isEmpty` is here
    /// for the same reason, and arrived the same way: the macOS view had grown
    /// it locally while the GTK box had no conflict check at all, so the two
    /// front ends disagreed about whether Commit is offered with unmerged
    /// files. Deciding it once is what stops that recurring.
    public var canCommit: Bool {
        !draftCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (amendLastCommit || !status.staged.isEmpty)
            && mergeState.allowsManualCommit
            && status.conflicted.isEmpty
            && !isBusy
    }

    /// Whether ✨ Generate has anything to send. An empty staged diff costs a
    /// request and describes nothing, so it is not a message worth asking for.
    ///
    /// That deliberately excludes an amend-only reword, where `canCommit` is
    /// true and this is not: the patch `generateCommitMessage` sends *is* the
    /// staged diff, so there would be nothing in the request to write a message
    /// about. Offering it there would need the last commit's own diff as the
    /// input instead, which is a different feature rather than a relaxed guard.
    public var canGenerateCommitMessage: Bool {
        !isGeneratingMessage && !isBusy && !status.staged.isEmpty
    }

    public func commit() {
        guard mergeState.allowsManualCommit else {
            errorMessage = Self.rebaseCommitRefusal
            return
        }
        let message = draftCommitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        // Amending an unborn HEAD dies on git's "You have nothing to amend" —
        // the UI disables the toggle, but a stale true (orphan checkout) must
        // not reach the command line either.
        let amend = amendLastCommit && !status.isUnborn
        let expectedHeadHash = status.headHash
        let committedDraftRevision = draftCommitMessageRevision
        // Only clear the box on success — a rejected hook must not eat the message.
        perform("Committing…", onSuccess: {
            // Typing can continue while a hook runs, including in another
            // window on this repository. That newer draft belongs to the user.
            if self.draftCommitMessageRevision == committedDraftRevision {
                self.draftCommitMessage = ""
            }
            self.amendLastCommit = false
        }) { client in
            // A terminal may have started a rebase since the last UI snapshot.
            guard client.inProgressOperation() != .rebase || client.isEditingRebaseCommit() else {
                throw GitError(message: Self.rebaseCommitRefusal, exitCode: -1)
            }
            if amend {
                // An external Continue or Abort must not redirect a prepared amend.
                guard let expectedHeadHash, try client.status().headHash == expectedHeadHash else {
                    throw GitError(message: "Can't amend: HEAD changed. Refresh and review the current commit first.",
                                   exitCode: -1)
                }
            }
            try client.commit(message: message, amend: amend)
        }
    }

    // MARK: Stash

    public func stashPush(message: String?, includeUntracked: Bool) {
        perform("Stashing…") { try $0.stashPush(message: message, includeUntracked: includeUntracked) }
    }

    public func stashApply(_ entry: StashEntry, pop: Bool) {
        perform(pop ? "Popping stash…" : "Applying stash…") { try $0.stashApply(entry, pop: pop) }
    }

    public func stashDrop(_ entry: StashEntry) {
        perform("Dropping stash…", invalidatesMessageGeneration: false) {
            try $0.stashDrop(entry)
        }
    }

    // MARK: Commit-targeted

    public func createBranchAtCommit(named name: String, hash: String) {
        perform("Creating branch…", invalidatesMessageGeneration: false) {
            try $0.createBranch(name, at: hash, checkout: false)
        }
    }

    public func createTag(named name: String, message: String?, at hash: String) {
        perform("Creating tag…", invalidatesMessageGeneration: false) {
            try $0.createTag(name: name, message: message, at: hash)
        }
    }

    public func checkoutCommit(_ hash: String) {
        perform("Checking out commit…") { try $0.checkout(branch: hash) }
    }

    /// `mainline` must be set (1 = first parent) when `hash` is a merge commit;
    /// bare cherry-picks/reverts of merges die on git's "is a merge but no -m
    /// option was given" — see the History context menu, which passes 1.
    public func cherryPick(_ hash: String, mainline: Int? = nil) {
        perform("Cherry-picking…") { try $0.cherryPick(hash, mainline: mainline) }
    }

    public func revert(_ hash: String, mainline: Int? = nil) {
        perform("Reverting…") { try $0.revert(hash, mainline: mainline) }
    }

    public func reset(to hash: String, mode: GitClient.ResetMode) {
        perform("Resetting…") { try $0.reset(to: hash, mode: mode) }
    }

    // MARK: - Selections / detail loading

    /// Superseded-load guard for `selectCommit`. Loads run on the serial repo
    /// queue, so completions can't reorder among themselves — but a completion
    /// CAN land after the selection has already moved on (most visibly after
    /// deselecting), and must not write a stale detail or failure over the
    /// newer state. Main-thread only: bumped here, compared in the completion.
    private var commitDetailGeneration = 0

    public func selectCommit(_ hash: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        // A fresh selection starts clean — a failure only ever describes the
        // most recently completed load.
        selectedCommitDetailFailed = false
        selectedCommitDetailErrorMessage = nil
        commitDetailGeneration += 1
        let generation = commitDetailGeneration
        guard let hash else {
            selectedCommitDetail = nil
            selectedCommitFileDiff = ""
            return
        }
        queue.async {
            let result = Result { try self.client.commitDetail(hash) }
            DispatchQueue.main.async {
                guard generation == self.commitDetailGeneration else { return }
                switch result {
                case .success(let detail?):
                    self.selectedCommitDetail = detail
                    self.selectedCommitDetailFailed = false
                    self.selectedCommitDetailErrorMessage = nil
                case .success(nil):
                    // git succeeded but the output didn't parse — still a
                    // failure, just without an error message to show.
                    self.selectedCommitDetail = nil
                    self.selectedCommitDetailFailed = true
                case .failure(let error):
                    self.selectedCommitDetail = nil
                    self.selectedCommitDetailFailed = true
                    self.selectedCommitDetailErrorMessage = error.localizedDescription
                }
                self.selectedCommitFileDiff = ""
            }
        }
    }

    /// Generation tokens for the two diff loads below. Selecting enqueues a
    /// load on the serial repo queue; without a token, deselecting (or
    /// switching files) while a load is in flight lets the stale completion
    /// write the *previous* file's diff back into the published state —
    /// resurrecting a diff for a file that is no longer selected. Main-thread
    /// only: bumped by the select methods (UI callbacks) and compared in the
    /// completion's main-queue hop.
    private var commitFileDiffGeneration = 0
    private var fileDiffGeneration = 0

    public func selectCommitFile(hash: String, path: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        commitFileDiffGeneration += 1
        let generation = commitFileDiffGeneration
        guard let path else {
            selectedCommitFileDiff = ""
            isLoadingCommitFileDiff = false
            return
        }
        selectedCommitFileDiff = ""
        isLoadingCommitFileDiff = true
        queue.async {
            let diff = (try? self.client.commitFileDiff(hash: hash, path: path)) ?? ""
            DispatchQueue.main.async {
                guard generation == self.commitFileDiffGeneration else { return }
                self.selectedCommitFileDiff = diff
                self.isLoadingCommitFileDiff = false
            }
        }
    }

    /// Loads the worktree/index diff for the file selected in the Changes pane.
    public func selectFile(_ change: FileChange?, staged: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        fileDiffGeneration += 1
        let generation = fileDiffGeneration
        guard let change else {
            selectedFileDiff = ""
            // A dropped in-flight load can no longer clear the flag — do it here.
            isLoadingDiff = false
            return
        }
        isLoadingDiff = true
        selectedFileDiff = ""
        queue.async {
            let diff: String
            if change.isUntracked {
                diff = (try? self.client.diffForUntracked(path: change.path)) ?? ""
            } else {
                diff = (try? self.client.diff(path: change.path, staged: staged)) ?? ""
            }
            DispatchQueue.main.async {
                guard generation == self.fileDiffGeneration else { return }
                self.selectedFileDiff = diff
                self.isLoadingDiff = false
            }
        }
    }

    // MARK: - Smart commit message

    private func invalidateCommitMessageGeneration() {
        guard activeMessageGenerationToken != nil else { return }
        activeMessageGenerationToken = nil
        isGeneratingMessage = false
    }

    private func finishCommitMessageGeneration(
        _ context: CommitMessageGenerationContext,
        error: String
    ) {
        guard activeMessageGenerationToken == context.token else { return }
        activeMessageGenerationToken = nil
        isGeneratingMessage = false
        messageGenerationError = error
    }

    private func acceptGeneratedCommitMessage(
        _ message: String,
        context: CommitMessageGenerationContext,
        generatedFrom stagedDiff: String,
        currentStagedDiff: String,
        onReplacement: ((CommitMessageReplacement) -> Void)?
    ) {
        guard activeMessageGenerationToken == context.token else { return }
        let accepted = context.accepts(
            activeToken: activeMessageGenerationToken,
            currentDraftRevision: draftCommitMessageRevision,
            currentStagedRevision: stagedContentRevision,
            generatedFrom: stagedDiff,
            currentStagedDiff: currentStagedDiff)
        activeMessageGenerationToken = nil
        isGeneratingMessage = false
        guard accepted else {
            // A status snapshot catches most staging changes. Comparing the
            // actual patch catches same-path edits that leave porcelain status
            // unchanged, and tells the user why no suggestion appeared.
            messageGenerationError = "Staged changes changed while the message was being generated. Generate again to use the latest changes."
            return
        }
        let replacement = CommitMessageReplacement(previousMessage: draftCommitMessage, message: message)
        if replacement.previousMessage != message { onReplacement?(replacement) }
        // The initiating native editor can apply the edit through its text
        // system first, registering undo. If it is gone, update the model here.
        // A callback that edits the draft again must not lose that newer text.
        if let message = replacement.replacing(draftCommitMessage) {
            draftCommitMessage = message
        }
    }

    /// An input method can begin editing marked text before it commits a new
    /// shared draft value. A pending suggestion no longer owns that input.
    func beginCommitMessageEditing() {
        invalidateCommitMessageGeneration()
    }

    /// Hop back through the main-thread-owned view model before scheduling the
    /// final git read. This keeps the async task from transferring its capture
    /// of the non-Sendable view model directly into a GCD closure.
    private func verifyGeneratedCommitMessage(
        _ message: String,
        context: CommitMessageGenerationContext,
        generatedFrom stagedDiff: String,
        onReplacement: ((CommitMessageReplacement) -> Void)?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let currentDiff = try self.client.stagedDiff()
                DispatchQueue.main.async { [weak self] in
                    self?.acceptGeneratedCommitMessage(
                        message,
                        context: context,
                        generatedFrom: stagedDiff,
                        currentStagedDiff: currentDiff,
                        onReplacement: onReplacement)
                }
            } catch {
                let failure = "Couldn’t read staged changes: \(error.localizedDescription)"
                DispatchQueue.main.async { [weak self] in
                    self?.finishCommitMessageGeneration(context, error: failure)
                }
            }
        }
    }

    /// Offers an accepted edit to the initiating UI on main before updating
    /// the draft itself, so a native editor can register text undo. The model
    /// still applies the edit when that editor has closed or no callback exists.
    public func generateCommitMessage(
        using generator: CommitMessageGenerator? = nil,
        onReplacement: ((CommitMessageReplacement) -> Void)? = nil
    ) {
        guard !isGeneratingMessage, !isBusy else { return }
        nextMessageGenerationToken &+= 1
        let context = CommitMessageGenerationContext(
            token: nextMessageGenerationToken,
            draftRevision: draftCommitMessageRevision,
            stagedRevision: stagedContentRevision)
        activeMessageGenerationToken = context.token
        isGeneratingMessage = true
        messageGenerationError = nil
        let branch = status.head
        queue.async { [weak self] in
            guard let self else { return }
            let stat: String
            let diff: String
            do {
                stat = try self.client.stagedDiffStat()
                diff = try self.client.stagedDiff()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finishCommitMessageGeneration(
                        context,
                        error: "Couldn’t read staged changes: \(error.localizedDescription)")
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      context.isCurrent(
                        activeToken: self.activeMessageGenerationToken,
                        currentDraftRevision: self.draftCommitMessageRevision,
                        currentStagedRevision: self.stagedContentRevision) else { return }
                let generator = generator ?? CommitMessageGenerator(configuration: LLMConfiguration.load())
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let message = try await generator.generateCommitMessage(
                            diffStat: stat, diff: diff, branch: branch)
                        await MainActor.run { [weak self] in
                            self?.verifyGeneratedCommitMessage(
                                message, context: context, generatedFrom: diff,
                                onReplacement: onReplacement)
                        }
                    } catch {
                        await MainActor.run { [weak self] in
                            self?.finishCommitMessageGeneration(
                                context, error: error.localizedDescription)
                        }
                    }
                }
            }
        }
    }
}
