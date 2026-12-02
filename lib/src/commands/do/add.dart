// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'package:gg_git/gg_git.dart';

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
// ignore: lines_longer_than_80_chars
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_localize_refs/gg_localize_refs.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_process/gg_process.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart';

import 'package:gg_multi_workspace/src/backend/add_repository_helper.dart';
import 'package:gg_multi_workspace/src/backend/dependency_repo_url.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_workspace/src/backend/git_attributes.dart';
import 'package:gg_multi_workspace/src/backend/git_handler.dart';
import 'package:gg_multi_workspace/src/backend/gitignore_lock_files.dart';
import 'package:gg_multi_workspace/src/backend/legacy_git_hooks.dart';
import 'package:gg_multi_workspace/src/backend/repo_setup.dart';

/// Resolves the repository URL of a hosted dependency.
/// Subset of [fetchDependencyRepoUrl] without named args, for test stubs.
typedef FetchRepoUrl = Future<String?> Function(String packageName);

/// A dependency the transitive clone wants to fetch into the ocean, together
/// with the manifest that declared it. The manifest is what a failure report
/// needs: the repository name alone (`base-dna`) does not tell the developer
/// which of the ocean's repos asks for it, nor under which name it is written
/// there (`@tssuite/base-dna`).
class _PlannedDep {
  _PlannedDep({
    required this.targetArg,
    required this.declaredAs,
    required this.manifestPath,
  });

  /// What is handed to `addRepositoryHelper`: a repo name or a full URL.
  final String targetArg;

  /// The dependency as written in the manifest, e.g. `@tssuite/base-dna`.
  final String declaredAs;

  /// Absolute path of the `pubspec.yaml` / `package.json` declaring it.
  final String manifestPath;
}

/// What became of one repo `gg do add` was to copy into the ticket.
class _CopyOutcome {
  _CopyOutcome({this.ticketDir, this.copiedDir, this.refusal});

  /// Its ticket folder; null when the ocean lacks it or it was refused.
  final Directory? ticketDir;

  /// Its ticket folder when this run copied it.
  final Directory? copiedDir;

  /// Why the repo the ocean holds was not copied, with the next step.
  final String? refusal;
}

/// The names in [oceanRepoNames] that [target] selects when read as a regular
/// expression, sorted so a run is reproducible.
///
/// The pattern is **anchored**: it has to describe the whole name. Without
/// that, `gg` would select every repository carrying those two letters
/// somewhere, and the plain-name form of the command — by far the common one —
/// would stop meaning what it says. `ds_.+` selects `ds_a` and `ds_b`; `gg`
/// selects `gg` alone.
///
/// Returns an empty list when [target] describes no name, and when it is no
/// valid regular expression at all — a url contains `.` and `/` and parses as
/// one, while `owner/repo[` does not, and neither may end the run. The caller
/// falls back to treating [target] as a plain name or url, which is what keeps
/// a repository the ocean does not hold yet cloneable by name.
List<String> matchOceanRepoNames(
  String target,
  Iterable<String> oceanRepoNames,
) {
  final RegExp pattern;
  try {
    // A non-capturing group so an alternation is anchored as a whole:
    // '^a|b$' would mean "starts with a, or ends with b".
    pattern = RegExp('^(?:$target)\$');
  } on FormatException {
    return const <String>[];
  }

  return oceanRepoNames.where(pattern.hasMatch).toList()..sort();
}

// #############################################################################
/// The [AddReposBetween] the ticket commands are handed: adds the repos
/// between [releases] and the ticket in [ticketDir] the way
/// `gg do add transitive for <releases>` does — `--no-fetch`, like
/// [WorkspaceRepoHost.addWithAddCommand]: an ocean repo on a feature branch,
/// or a network hiccup, must not fail a commit, push or review half way.
Future<List<String>> addReposBetweenWithAddCommand({
  required Directory ticketDir,
  required Set<String> releases,
  required GgLog ggLog,
}) {
  final ticketPath = path.absolute(ticketDir.path);
  return AddCommand(
    ggLog: ggLog,
    executionPath: ticketPath,
    oceanWorkspacePath: WorkspaceUtils.defaultOceanWorkspacePath(
      workingDir: ticketPath,
    ),
  ).addReposBetween(ticketPath: ticketPath, releases: releases, fetch: false);
}

// #############################################################################
/// Command to add a repo or all repos of an organization to ocean+ticket.
/// In ticket mode it also auto-clones transitive deps and re-localizes refs.
/// Use `--force` to overwrite an existing repo in the ocean.
/// `--organization` may be given multiple times to add all repos of several
/// organization folders of the ocean at once. `--no-localize`
/// copies the repos without rewriting their references to local paths.
/// By default only the requested repos are copied: the repos between them in
/// the dependency graph stay out of the ticket. `--transitive` copies those
/// too; `~/.gg_rc` (`{"do": {"add": {"transitive": true}}}`, see [GgRc])
/// makes that the default. `gg do add transitive for <repo>…` adds them
/// afterwards — only the repos above `<repo>`, which its breaking release
/// strands (see [ReposBetween]); `gg do add transitive` without `for` asks
/// about every ticket repo. The ticket commands do the former by themselves
/// once a recorded release breaks, through [addReposBetweenWithAddCommand].
class AddCommand extends Command<dynamic> {
  /// Constructor. [localizeRefs], [backupPublishTo], [systemCommit] and
  /// [processRunner] reach the localization only when [ticketLocalizer] is
  /// null; [unlocalizeRefs] is ignored.
  AddCommand({
    required this.ggLog,
    GitHandler? gitCloner,
    GitHubPlatform? gitHubPlatform,
    AzureDevOpsPlatform? azureDevOpsPlatform,
    ProcessRunner? processRunner,
    String? oceanWorkspacePath,
    String? executionPath,
    gg.GgSystemCommit? systemCommit,
    SortedProcessingList? sortedProcessingList,
    @Deprecated('Unused: change-refs-to-local repairs legacy refs itself')
    ChangeRefsToPubDev? unlocalizeRefs,
    ChangeRefsToLocal? localizeRefs,
    BackupPublishTo? backupPublishTo,
    TicketLocalizer? ticketLocalizer,
    Graph? graph,
    FetchRepoUrl? fetchRepoUrl,
    this._pubDevPackageExists,
    SelectOrganization? selectOrganization,
    RepoFreshness? repoFreshness,
    DuplicateRepoCleanup? duplicateRepoCleanup,
    DefaultBranch? defaultBranch,
    GitRetry gitRetry = const GitRetry(),
    this._gitVersion = const GitVersion(),
    ReadSettings? readSettings,
    ReposBetween? reposBetween,
    // coverage:ignore-start
  }) : _readSettings = readSettings ?? _builtInSettings,
       _reposBetween = reposBetween ?? ReposBetween(ggLog: ggLog, graph: graph),
       _selectOrganization = selectOrganization ?? defaultSelectOrganization,
       _repoFreshness = repoFreshness ?? RepoFreshness(ggLog: ggLog),
       _defaultBranch = defaultBranch ?? DefaultBranch(ggLog: ggLog),
       _duplicateRepoCleanup =
           duplicateRepoCleanup ?? const DuplicateRepoCleanup(),
       gitCloner = gitCloner ?? GitHandler(ggLog: ggLog, gitRetry: gitRetry),
       _gitRetry = gitRetry,
       gitHubPlatform = gitHubPlatform ?? GitHubPlatform(),
       azureDevOpsPlatform = azureDevOpsPlatform ?? AzureDevOpsPlatform(),
       processRunner = processRunner ?? ggRunProcess,
       executionPath = executionPath ?? Directory.current.path,
       oceanWorkspacePath =
           oceanWorkspacePath ?? WorkspaceUtils.defaultOceanWorkspacePath(),
       _sortedProcessingList =
           sortedProcessingList ?? SortedProcessingList(ggLog: ggLog),
       _ticketLocalizer =
           ticketLocalizer ??
           TicketLocalizer(
             ggLog: ggLog,
             localizeRefs: localizeRefs,
             backupPublishTo: backupPublishTo,
             systemCommit: systemCommit,
             processRunner: processRunner,
           ),
       _graph = graph ?? Graph(ggLog: ggLog),
       _fetchRepoUrl = fetchRepoUrl ?? fetchDependencyRepoUrl
  // coverage:ignore-end
  {
    argParser.addFlag(
      'force',
      abbr: 'f',
      help: 'Overwrite existing repository in ocean.',
      defaultsTo: false,
    );
    argParser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Enable verbose logging.',
      defaultsTo: false,
    );
    argParser.addFlag(
      'localize',
      help: 'Localize the refs after copying (default)',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addMultiOption(
      'org',
      help: 'Add all repos of an ocean organization folder',
    );
    argParser.addFlag(
      'all',
      help: 'Add all repositories of the ocean to the ticket.',
      defaultsTo: false,
      negatable: false,
    );
    argParser.addFlag(
      'transitive',
      help:
          'Also add the repos between the ticket repos (off by default; '
          '~/.gg_rc can turn it on)',
      defaultsTo: false,
      negatable: true,
    );
    argParser.addFlag(
      'fetch',
      help:
          'Bring the repos this run reasons about to origin/<default branch> '
          'first (default)',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addFlag(
      'heal',
      help: 'Trash the ocean folders a repository rename left behind (default)',
      defaultsTo: true,
      negatable: true,
    );
  }

  /// The log function.
  final GgLog ggLog;

  /// Instance to handle cloning.
  final GitHandler gitCloner;

  /// Optional GitHub platform instance to handle GitHub-specific operations.
  final GitHubPlatform? gitHubPlatform;

  /// Lists the repositories of an Azure DevOps organization.
  final AzureDevOpsPlatform azureDevOpsPlatform;

  /// The repositories each organization offers, listed once per run.
  ///
  /// Every plain name this run resolves — the targets and every missing
  /// transitive dependency — is checked against these lists, so they are
  /// shared by all of them and renewed per run, not per command instance.
  late OrganizationRepoLists _repoLists;

  /// Instance to handle running general processes.
  final ProcessRunner processRunner;

  /// Retries a git network command the remote dropped.
  final GitRetry _gitRetry;

  /// Tells whether git refreshes `origin/HEAD` while it fetches.
  final GitVersion _gitVersion;

  /// The canonical paths of the ocean repos this run has brought to the
  /// state of their remote: fetched with their tags and fast-forwarded.
  final Set<String> _oceanReposOnRemoteState = <String>{};

  /// Resolved ocean path.
  final String oceanWorkspacePath;

  /// The path from which the command was executed.
  final String executionPath;

  /// Brings the repositories this run reasons about to their remote state.
  final RepoFreshness _repoFreshness;

  /// Names the branch a repository's remote declares as its default.
  final DefaultBranch _defaultBranch;

  /// Trashes the ocean folders a repository rename left behind.
  final DuplicateRepoCleanup _duplicateRepoCleanup;

  /// Sorted processing helper for ticket-wide iteration.
  final SortedProcessingList _sortedProcessingList;

  /// Localizes the refs between the ticket repos and commits gg's changes.
  final TicketLocalizer _ticketLocalizer;

  /// Graph helper for determining nodes between endpoints.
  final Graph _graph;

  /// Resolves a hosted-dep repo URL; tests inject stubs (incl. throwing).
  final FetchRepoUrl _fetchRepoUrl;

  /// Asks pub.dev about a dependency no lock file knows; tests inject stubs.
  final PubDevPackageExists? _pubDevPackageExists;

  /// Asks which organization a plain repo name refers to when several own it.
  final SelectOrganization _selectOrganization;

  /// Reads the user's settings — `GgRc.load`, which gg_multi hands in so
  /// `gg do add` reads `~/.gg_rc`. Without, the built-in defaults hold:
  /// no other construction — a test above all — reads or writes the file.
  final ReadSettings _readSettings;

  static GgRc _builtInSettings({required GgLog ggLog}) => const GgRc.defaults();

  /// Finds the repos a breaking release strands between the ticket repos.
  final ReposBetween _reposBetween;

  /// The keys of the `~/.gg_rc` setting that presets `--[no-]transitive`.
  static const List<String> _transitiveSetting = <String>[
    'do',
    'add',
    'transitive',
  ];

  /// The word that turns `gg do add transitive [for <repo>…]` into adding
  /// the repos between instead of repos by name.
  static const String _transitiveWord = 'transitive';

  @override
  String get name => 'add';

  @override
  String get description =>
      'Add a repo or a whole organization to the ticket.\n'
      'A target may be a regular expression matching ocean repo names, '
      'e.g. "ds_.+".\n'
      '"gg do add transitive for <repo>" adds the repos between <repo> and '
      'the ticket repos depending on it — what a breaking release of <repo> '
      'needs.';

  @override
  Future<void> run() async {
    var targets = argResults!.rest;
    final bool force = argResults!['force'] as bool;
    final String? ticketPath = WorkspaceUtils.detectTicketPath(executionPath);
    final bool verbose = argResults!['verbose'] as bool? ?? false;
    final bool localize = argResults!['localize'] as bool? ?? true;
    final orgs = argResults!['org'] as List<String>;
    final bool all = argResults!['all'] as bool;
    final bool fetch = argResults!['fetch'] as bool? ?? true;
    final bool heal = argResults!['heal'] as bool? ?? true;

    if (targets.isEmpty && !all && orgs.isEmpty) {
      throw UsageException('Missing target parameter.', usage);
    }

    // Read first — and written on the first run — so ~/.gg_rc exists after
    // the first `gg do add`, whatever it adds.
    final settings = _readSettings(ggLog: ggLog);

    // `gg do add transitive [for <repo>…]` names no repos to add, but the
    // releases whose dependents are missing.
    if (targets.isNotEmpty && targets.first == _transitiveWord) {
      if (ticketPath == null) {
        throw UsageException(
          '"gg do add transitive" can only be used from inside a ticket '
          'workspace.',
          usage,
        );
      }
      await addReposBetween(
        ticketPath: ticketPath,
        releases: _transitiveReleases(targets),
        fetch: fetch,
        verbose: verbose,
        localize: localize,
      );
      return;
    }

    ggLog(cDetail('\n✓ Copying repos'));
    _repoLists = _newRepoLists();
    _oceanReposOnRemoteState.clear();

    // A flag on the command line wins; otherwise ~/.gg_rc decides.
    final bool transitiveFromCli = argResults!.wasParsed('transitive');
    final bool transitiveRepos = transitiveFromCli
        ? argResults!['transitive'] as bool
        : settings.flag(_transitiveSetting);

    // Both options take their repositories from the ocean and
    // copy them into a ticket, so outside of one there is nothing to do.
    if (ticketPath == null && (all || orgs.isNotEmpty)) {
      throw UsageException(
        '--all and --org can only be used from inside a ticket workspace.',
        usage,
      );
    }

    // Maintenance: a workspace created before gg grouped its repositories by
    // organization still holds them flat. Move them first, so everything
    // below sees a single layout.
    migrateToOrgFolders(workspacePath: oceanWorkspacePath, ggLog: ggLog);

    // A repository rename leaves the ocean holding the same repository twice,
    // and the dependency graph then drops one of the two by folder order —
    // which is as likely to drop the current checkout as the stale one.
    // Repairing it here means the user never has to know it happened.
    if (heal) {
      await _healOcean();
    }

    if (ticketPath != null) {
      // A ticket goes the opposite way: it holds its repos flat, so the ones
      // an older gg put into organization folders move back up. The ticket is
      // localized at the end of this run, which repairs the relative path
      // references the move invalidates.
      migrateTicketToFlatFolders(ticketPath: ticketPath, ggLog: ggLog);
    }

    // A target may select several ocean repos at once — »ds_.+« adds every
    // repository whose name starts with »ds_«. Expanded only now: the
    // migrations above decide which folders the ocean has.
    final namedTargets = targets.toSet();
    targets = _expandTargetPatterns(targets);

    // If not in a ticket workspace: keep original behaviour (no graph logic).
    if (ticketPath == null) {
      await runWithLimit(
        targets,
        4,
        (targetArg) => addRepositoryHelper(
          targetArg: targetArg,
          ggLog: ggLog,
          gitCloner: gitCloner,
          gitHubPlatform: gitHubPlatform,
          azureDevOpsPlatform: azureDevOpsPlatform,
          repoLists: _repoLists,
          workspacePath: oceanWorkspacePath,
          force: force,
          logIfAlreadyAdded: true,
          selectOrganization: _selectOrganization,
        ),
      );
      if (heal) {
        await _healOcean();
      }
      return;
    }

    // Ticket mode: ensure requested repos are present in ocean first.
    final requestedRepoNames = <String>{};

    // The organization a target names is the only thing that tells two
    // same-named ocean repos apart — the name alone would always resolve to
    // the first of them. Kept per repo name for the copy step below.
    final requestedRepoUrls = <String, String>{};

    for (final targetArg in targets) {
      final repoName = extractRepoName(targetArg);
      if (repoName != null) {
        requestedRepoNames.add(repoName);
        if (RepoFolderResolver.urlIdentity(targetArg) != null) {
          requestedRepoUrls[repoName] = targetArg;
        }
      }
    }

    // --all and --org name repos that are already in the ocean, so
    // they join the requested ones after the cloning step below.
    if (all) {
      requestedRepoNames.addAll(_allOceanRepoNames());
    }
    if (orgs.isNotEmpty) {
      requestedRepoNames.addAll(_oceanRepoNamesOfOrgs(orgs));
    }

    if (requestedRepoNames.isEmpty) {
      ggLog(cWarn('No repositories to add.'));
      return;
    }

    await runWithLimit(
      targets,
      4,
      (targetArg) => addRepositoryHelper(
        targetArg: targetArg,
        ggLog: ggLog,
        gitCloner: gitCloner,
        gitHubPlatform: gitHubPlatform,
        azureDevOpsPlatform: azureDevOpsPlatform,
        repoLists: _repoLists,
        workspacePath: oceanWorkspacePath,
        force: force,
        // When inside a ticket we do not spam "already added" messages.
        logIfAlreadyAdded: false,
        selectOrganization: _selectOrganization,
        // We intentionally do not copy here; we copy after graph processing.
      ),
    );
    if (heal && !transitiveRepos) {
      await _healOcean();
    }

    // The whole graph machinery below exists to find the repos that lie
    // between the ticket repos. Without --transitive — the default — only
    // the requested repos are copied, so neither the clone step nor the
    // graph is needed.
    final betweenNodes = <Node>[];

    if (transitiveRepos) {
      await _cloneMissingDeps(
        requestedRepoNames: requestedRepoNames,
        ticketPath: ticketPath,
        fetch: fetch,
      );
      // Once after all clones, before the graph reads the ocean.
      if (heal) {
        await _healOcean();
      }

      // Ticket-shadowed: an edge only the ticket has pulls its repos in too.
      Map<String, Node> allNodes = const {};
      try {
        allNodes = await _graph.get(
          directory: Directory(oceanWorkspacePath),
          ggLog: ggLog,
          packageDirs: graphPackageDirs(
            oceanPath: oceanWorkspacePath,
            ticketPath: ticketPath,
          ).dirs,
        );
      } catch (e) {
        ggLog(cError('Failed to build dependency graph: $e'));
        allNodes = const {};
      }

      // Endpoints = CLI-requested repos + repos already in the ticket.
      final endpointsByName = <String, Node>{};

      // Endpoints based on requested repositories ----------------------------
      for (final name in requestedRepoNames) {
        final node = findNode(packageName: name, nodes: allNodes);
        if (node != null) {
          endpointsByName.putIfAbsent(node.name, () => node);
        }
      }

      // Additional endpoints from existing ticket repositories ---------------
      final existingTicketRepos = RepoFolderResolver.repoDirs(ticketPath);

      for (final repoDir in existingTicketRepos) {
        final repoName =
            RepoFolderResolver.packageName(repoDir) ??
            path.basename(repoDir.path);
        final node = findNode(packageName: repoName, nodes: allNodes);
        if (node != null) {
          endpointsByName.putIfAbsent(node.name, () => node);
        }
      }

      final endpoints = endpointsByName.values.toList();

      if (endpoints.length >= 2) {
        betweenNodes.addAll(_graph.getNodesBetween(allNodes, endpoints));
      }
    } else {
      final why = transitiveFromCli
          ? '--no-transitive'
          : settings.isSet(_transitiveSetting)
          ? '${settings.file?.path ?? GgRc.fileName}: '
                '${GgRc.keyPath(_transitiveSetting)} = false'
          : 'default';
      ggLog(
        cDetail(
          'Skip adding transitive repos ($why). gg adds them once a release '
          'breaks their dependents.',
        ),
      );
    }

    // Use the directory name, not the (primary) package name: for a
    // cross-language bridge repo the Dart package name differs from the
    // folder name, and the copy step locates repos by folder name.
    final betweenNames = betweenNodes.map(
      (n) => path.basename(n.directory.path),
    );

    await _copyAndLocalize(
      ticketPath: ticketPath,
      repoNames: <String>{...requestedRepoNames, ...betweenNames},
      repoUrls: requestedRepoUrls,
      verbose: verbose,
      localize: localize,
      // What a pattern, --all or --org selected may turn out to be no repo.
      selected: requestedRepoNames
          .difference({
            for (final target in targets)
              if (namedTargets.contains(target)) ?extractRepoName(target),
          })
          .difference(betweenNames.toSet()),
    );

    ggLog(cDetail('✔ Successfully added repos'));
  }

  // ...........................................................................
  /// Adds to the ticket at [ticketPath] the ocean repos between its repos and
  /// [releases] (every ticket repo when null) and returns their folder names.
  ///
  /// The ocean first gets the dependencies of the ticket repos it lacks — a
  /// repo it lacks cannot be found between them; the repos it clones are
  /// brought to their remote state unless [fetch] is false. Like a regular
  /// add, the closure of the ticket repos (helix, the `dna_*` packages, …) is
  /// never fetched as a whole. A release is a ticket repo's folder name,
  /// package name or a pattern of folder names; one naming no ticket repo
  /// throws — its dependents cannot be meant —, and so does an ocean graph
  /// that does not build: nothing could be said about the repos between.
  Future<List<String>> addReposBetween({
    required String ticketPath,
    Set<String>? releases,
    bool fetch = true,
    bool verbose = false,
    bool localize = true,
  }) async {
    if (releases != null) {
      releases = _ticketReposNamed(ticketPath, releases);
    }

    final what = releases == null
        ? 'the ticket repos'
        : (releases.toList()..sort()).join(', ');
    ggLog(cDetail('\n✓ Adding the repos between the ticket and $what'));
    _repoLists = _newRepoLists();
    _oceanReposOnRemoteState.clear();
    // No requested repos: the scan reads the ticket repos' manifests for the
    // dependencies the ocean lacks anyway, and seeding them would walk —
    // and fetch — their whole closure.
    await _cloneMissingDeps(
      requestedRepoNames: const <String>{},
      ticketPath: ticketPath,
      fetch: fetch,
    );

    final between = await _reposBetween.find(
      ticketPath: ticketPath,
      oceanPath: oceanWorkspacePath,
      from: releases,
    );
    if (between.error != null) {
      brokenGraphReport(between.error!).forEach(ggLog);
      throw Exception(
        cError('Could not find the repos between: ${between.error}'),
      );
    }
    if (between.names.isEmpty) {
      ggLog(cDetail('✔ No repos missing between them'));
      return const <String>[];
    }

    await _copyAndLocalize(
      ticketPath: ticketPath,
      repoNames: between.names.toSet(),
      repoUrls: const <String, String>{},
      verbose: verbose,
      localize: localize,
    );
    ggLog(cDetail('✔ Successfully added ${between.names.join(', ')}'));
    return between.names;
  }

  // ...........................................................................
  /// The repository lists of the organizations, fresh for one run: every
  /// plain name it resolves is checked against them.
  OrganizationRepoLists _newRepoLists() => OrganizationRepoLists(
    gitHubPlatform: gitHubPlatform,
    azureDevOpsPlatform: azureDevOpsPlatform,
  );

  // ...........................................................................
  /// The folder names of the ticket repos [names] select: a folder name, a
  /// package name the repo declares, or a pattern of folder names
  /// ([matchOceanRepoNames]). Throws for a name that selects none.
  Set<String> _ticketReposNamed(String ticketPath, Set<String> names) {
    final packageNames = <String, Set<String>>{
      for (final dir in RepoFolderResolver.repoDirs(ticketPath))
        path.basename(dir.path): RepoFolderResolver.packageNames(dir),
    };
    final result = <String>{};
    final unknown = <String>[];
    for (final name in names) {
      final selected = <String>{
        for (final MapEntry(key: folder, value: aliases)
            in packageNames.entries)
          if (aliases.contains(name)) folder,
        ...matchOceanRepoNames(name, packageNames.keys),
      };
      if (selected.isEmpty) {
        unknown.add(name);
      }
      result.addAll(selected);
    }
    if (unknown.isNotEmpty) {
      final list = (unknown..sort()).join(' ');
      final one = unknown.length == 1;
      throw Exception(
        cError(
          '$list ${one ? 'is' : 'are'} not in the ticket. '
          'Add ${one ? 'it' : 'them'} first with gg do add $list.',
        ),
      );
    }
    return result;
  }

  // ...........................................................................
  /// The releases `gg do add transitive [for <repo>…]` names in [targets],
  /// whose first word is `transitive` — null for every ticket repo.
  ///
  /// `for` without a repo is a mistake, not »every ticket repo«: whoever
  /// typed it meant to name one.
  Set<String>? _transitiveReleases(List<String> targets) {
    if (targets.length == 1) {
      return null;
    }
    if (targets[1] != 'for' || targets.length == 2) {
      throw UsageException(
        'Use "gg do add transitive" or '
        '"gg do add transitive for <repo> [<repo>…]".',
        usage,
      );
    }
    return targets.skip(2).toSet();
  }

  // ...........................................................................
  /// Moves the checkouts a repository rename left behind out of the ocean,
  /// see [DuplicateRepoCleanup]. Runs before the clones and again after
  /// them, see [isFormerNameCheckoutOf].
  Future<void> _healOcean() => _duplicateRepoCleanup.run(
    workspacePath: oceanWorkspacePath,
    rootPath: path.dirname(oceanWorkspacePath),
    ggLog: ggLog,
  );

  // ...........................................................................
  /// Clones the missing dependencies of [requestedRepoNames] and of the
  /// ticket repos into the ocean, until neither the registries nor the
  /// organizations' repository lists find anything new.
  ///
  /// What the registries could not attribute, the organizations' own
  /// repository lists still can — and a repo cloned that way is scanned by
  /// the registry pass again.
  Future<void> _cloneMissingDeps({
    required Set<String> requestedRepoNames,
    required String ticketPath,
    required bool fetch,
  }) async {
    final clonedOrgRepos = <String>{};
    final attemptedOrgRepos = <String>{};
    final updated = <String>{};
    final missingOceanRepos = MissingOceanRepos(
      repoLists: _repoLists,
      pubDevPackageExists: _pubDevPackageExists,
    );
    MissingOceanReposReport? lastReport;
    while (true) {
      await _cloneMissingTransitiveDeps(
        ggLog: ggLog,
        requestedRepoNames: requestedRepoNames,
        extraSeeds: clonedOrgRepos,
        ticketPath: ticketPath,
        fetch: fetch,
        updated: updated,
      );

      final (:cloned, :report) = await _cloneMissingOrgRepos(
        ggLog: ggLog,
        requestedRepoNames: requestedRepoNames,
        ticketPath: ticketPath,
        attempted: attemptedOrgRepos,
        missingOceanRepos: missingOceanRepos,
      );
      lastReport = report;
      if (cloned.isEmpty) {
        break;
      }
      clonedOrgRepos.addAll(cloned);
    }

    // What the search could not decide, once, after the last round.
    _reportIncompleteSearch(lastReport, ggLog);
  }

  // ...........................................................................
  /// Copies [repoNames] into the ticket at [ticketPath], writes its config
  /// files and localizes it, unless not to [localize]. Throws for a repo that
  /// is no ticket repo then; one of the [selected] ones is only warned about.
  Future<void> _copyAndLocalize({
    required String ticketPath,
    required Set<String> repoNames,
    required Map<String, String> repoUrls,
    required bool verbose,
    required bool localize,
    Set<String> selected = const <String>{},
  }) async {
    final ticketDir = Directory(ticketPath);
    final GgLog taskLog = verbose ? ggLog : <String>[].add;

    final outcomes = await _copyReposToTicket(
      ticketPath: ticketPath,
      repoNames: repoNames,
      repoUrls: repoUrls,
      ggLog: taskLog,
      reportLog: ggLog,
    );
    final copiedDirs = <String>{
      for (final outcome in outcomes.values) ?outcome.copiedDir?.path,
    };

    // The ticket repos, listed once: nothing below adds or removes one.
    final nodes = await _sortedProcessingList.get(
      directory: ticketDir,
      ggLog: taskLog,
    );

    // Taken before gg writes anything: what is dirty now is the user's.
    final baseline = localize
        ? await _ticketLocalizer.baseline(
            RepoFolderResolver.repoDirs(ticketPath),
          )
        : const <String, RepoBaseline>{};

    // Write config files (workspace, .gitattributes) before commit.
    await GgStatusPrinter<void>(
      message: 'Writing project config files',
      ggLog: ggLog,
      dark: true,
    ).run(
      () => _writeProjectConfigFiles(
        ticketDir: ticketDir,
        nodes: nodes,
        ggLog: taskLog,
      ),
    );

    // Finally localize the references of the whole ticket in one pass.
    if (localize) {
      await GgStatusPrinter<void>(
        message: 'Localize dependencies',
        ggLog: ggLog,
        dark: true,
      ).run(
        () => _localizeTicket(
          ticketDir: ticketDir,
          nodes: nodes,
          baseline: baseline,
          copiedDirs: copiedDirs,
          ggLog: taskLog,
        ),
      );
    } else {
      // Without localization the ticket description is still kept current — it
      // describes which repos the ticket holds, not how they reference another.
      await _writeTicketJson(
        ticketDir: ticketDir,
        nodes: nodes,
        ggLog: taskLog,
      );
      await _installDependencies(copiedDirs: copiedDirs, ggLog: taskLog);
      ggLog(cDetail('Skip localizing references (--no-localize).'));
    }

    // A repo the ticket commands do not list was not added.
    _throwUnlessInTicket(
      ticketPath: ticketPath,
      nodes: nodes,
      outcomes: outcomes,
      selected: selected,
    );
  }

  // ...........................................................................
  /// Throws when a repo of [outcomes] is none of the ticket repos [nodes],
  /// naming why and what to do for each; the [selected] ones only warn.
  void _throwUnlessInTicket({
    required String ticketPath,
    required List<Node> nodes,
    required Map<String, _CopyOutcome> outcomes,
    required Set<String> selected,
  }) {
    bool isListed(Directory dir) =>
        nodes.any((node) => path.equals(node.directory.path, dir.path));

    final missing = <String>[];
    for (final MapEntry(key: name, value: outcome) in outcomes.entries) {
      final dir = outcome.ticketDir;
      if (dir != null && isListed(dir)) {
        continue;
      }
      final why = outcome.refusal ?? _whyNot(name, dir, nodes, ticketPath);
      if (selected.contains(name)) {
        ggLog(cWarn('Skipped $name: $why'));
        continue;
      }
      missing.add(name);
      ggLog(cError('✗ $name is no repo of the ticket: ') + why);
    }
    if (missing.isEmpty) {
      return;
    }

    throw Exception(
      cError('Could not add ${(missing..sort()).join(', ')} to the ticket.'),
    );
  }

  // ...........................................................................
  /// Why the repo [name] in the ticket folder [dir] is none of the ticket
  /// repos [nodes] of [ticketPath], and what to do.
  String _whyNot(
    String name,
    Directory? dir,
    List<Node> nodes,
    String ticketPath,
  ) {
    if (dir == null) {
      return 'the ocean has no repository $name. Check the name, or add the '
          'repository by its url: gg do add <url>';
    }

    String rel(Directory d) =>
        RepoFolderResolver.relativePath(workspacePath: ticketPath, repoDir: d);
    final names = <String>{
      path.basename(dir.path),
      ...RepoFolderResolver.packageNames(dir),
    };
    for (final rival in nodes) {
      final taken = rival.aliases.where(names.contains);
      if (taken.isNotEmpty) {
        final rename = isGitOnlyRepo(dir)
            ? 'Rename the package in ${rel(rival.directory)}'
            : 'Rename one of the two packages';
        return 'its name ${taken.first} is taken by ${rel(rival.directory)}. '
            '$rename, or move ${rel(dir)} out of the ticket';
      }
    }

    return 'the ticket folder ${rel(dir)} is no git repository and has no '
        'pubspec.yaml or package.json naming a package. Move it out of the '
        'ticket, then run gg do add $name again';
  }

  // ...........................................................................
  /// The reason not to copy the ocean repo [srcDir] to [destDir], or null.
  String? _refusalToCopy({
    required String repoName,
    required Directory srcDir,
    required Directory destDir,
    required String ticketPath,
  }) {
    final ocean = path.relative(
      srcDir.path,
      from: path.dirname(oceanWorkspacePath),
    );
    if (path.basename(srcDir.path).startsWith('.')) {
      return '$ocean is a hidden folder, which the ticket commands skip. '
          'Work on it in the ocean instead of in a ticket';
    }
    if (destDir.existsSync() && destDir.listSync().isNotEmpty) {
      if (_sameRepository(srcDir, destDir)) {
        return null;
      }
      final ticket = path.relative(destDir.path, from: ticketPath);
      return 'the ticket folder $ticket holds another repository than '
          '$ocean. Move it out of the ticket, then run gg do add $repoName '
          'again';
    }
    final isRepo =
        hasGitEntry(srcDir) ||
        File(path.join(srcDir.path, 'pubspec.yaml')).existsSync() ||
        declaresNpmPackage(srcDir);
    if (!isRepo) {
      return '$ocean is no git repository and has no pubspec.yaml or '
          'package.json naming a package. Clone it into the ocean again with '
          'gg do add $repoName --force';
    }
    return null;
  }

  // ...........................................................................
  /// Whether [a] and [b] are checkouts of one repository: the same remote, or
  /// none for both.
  static bool _sameRepository(Directory a, Directory b) {
    String? identity(Directory dir) {
      final url = RepoFolderResolver.remoteUrl(dir);
      return url == null ? null : RepoFolderResolver.urlIdentity(url) ?? url;
    }

    return identity(a) == identity(b);
  }

  /// Installs the dependencies of the repos copied now — several at a time
  /// where they cannot get in each other's way, see
  /// [installReposDependencies]. A failure is always shown, also without
  /// `--verbose`.
  Future<void> _installDependencies({
    required Set<String> copiedDirs,
    required GgLog ggLog,
  }) => installReposDependencies(
    dirs: <Directory>[for (final dir in copiedDirs) Directory(dir)],
    ggLog: ggLog,
    processRunner: processRunner,
    errorLog: this.ggLog,
  );

  /// Asks pub.dev for the repository url of every hosted dependency the
  /// manifests of [repoDirs] declare that is neither in [knownPackages] nor
  /// in [cache] yet, several at a time, and keeps the answers in [cache] —
  /// null for a package pub.dev could not answer for.
  Future<void> _lookUpHostedDependencies({
    required List<Directory> repoDirs,
    required Set<String> knownPackages,
    required Map<String, String?> cache,
  }) async {
    final names = <String>{};
    for (final repoDir in repoDirs) {
      final pubspecFile = File(path.join(repoDir.path, 'pubspec.yaml'));
      if (!pubspecFile.existsSync()) {
        continue;
      }
      final Pubspec parsed;
      try {
        parsed = Pubspec.parse(pubspecFile.readAsStringSync());
      } catch (_) {
        continue; // the scan skips an unparseable pubspec as well
      }
      for (final deps in [parsed.dependencies, parsed.devDependencies]) {
        for (final MapEntry(key: name, value: dep) in deps.entries) {
          if (dep is HostedDependency &&
              !knownPackages.contains(name) &&
              !cache.containsKey(name)) {
            names.add(name);
          }
        }
      }
    }

    final pending = names.toList();
    await gg.runInParallel<void>(
      count: pending.length,
      maxParallel: gg.GgParallelism.network,
      // The lookups log nothing.
      ggLog: ggLog,
      task: (index, _) async {
        try {
          cache[pending[index]] = await _fetchRepoUrl(pending[index]);
        } catch (_) {
          cache[pending[index]] = null;
        }
      },
    );
  }

  /// Folder names of all repositories of the ocean.
  /// Replaces every target that selects ocean repositories as a regular
  /// expression by the names it selects, and reports what it expanded to.
  ///
  /// A target matching nothing is passed through untouched, so a plain name
  /// or url still reaches [addRepositoryHelper] and a repository the ocean
  /// does not have yet is still cloned.
  List<String> _expandTargetPatterns(List<String> targets) {
    if (targets.isEmpty) {
      return targets;
    }

    final oceanRepoNames = _allOceanRepoNames();
    final result = <String>[];

    for (final target in targets) {
      final matches = matchOceanRepoNames(target, oceanRepoNames);

      // One match under its own name is what a plain repo name does anyway —
      // saying it expanded would be noise.
      if (matches.length == 1 && matches.first == target) {
        result.add(target);
        continue;
      }

      if (matches.isEmpty) {
        result.add(target);
        continue;
      }

      ggLog(cDetail('  » $target matches ${matches.join(', ')}'));
      result.addAll(matches);
    }

    // Two patterns may well select the same repository.
    return result.toSet().toList();
  }

  // ...........................................................................
  Set<String> _allOceanRepoNames() => <String>{
    for (final repoDir in RepoFolderResolver.repoDirs(oceanWorkspacePath))
      path.basename(repoDir.path),
  };

  /// Folder names of the repositories that sit in one of the `<ocean>/<org>`
  /// folders named in [orgs]. Repositories that still lie flat in the ocean
  /// workspace belong to no organization folder and are never returned.
  Set<String> _oceanRepoNamesOfOrgs(List<String> orgs) {
    final result = <String>{};

    for (final org in orgs) {
      final namesOfOrg = <String>{};

      for (final repoDir in RepoFolderResolver.repoDirs(oceanWorkspacePath)) {
        final segments = path.split(
          RepoFolderResolver.relativePath(
            workspacePath: oceanWorkspacePath,
            repoDir: repoDir,
          ),
        );
        if (segments.length < 2) {
          continue;
        }
        if (segments.first.toLowerCase() == org.toLowerCase()) {
          namesOfOrg.add(segments.last);
        }
      }

      // A typo in the organization name would otherwise silently add nothing.
      if (namesOfOrg.isEmpty) {
        ggLog(
          cWarn(
            'No repositories found for organization $org '
            'in the ocean.',
          ),
        );
      }
      result.addAll(namesOfOrg);
    }

    return result;
  }

  // Ticket support helpers
  // ...........................................................................
  /// Clones the missing dependencies of [requestedRepoNames] and
  /// [extraSeeds], of what they reach and of the repos in [ticketPath]
  /// (scanned, never fetched); loops to a fixpoint. [updated] holds the repos
  /// already brought to their remote state, across calls. See CLAUDE.md,
  /// »Cloning missing dependencies«.
  Future<void> _cloneMissingTransitiveDeps({
    required GgLog ggLog,
    required Set<String> requestedRepoNames,
    required String ticketPath,
    required bool fetch,
    required Set<String> updated,
    Set<String> extraSeeds = const <String>{},
  }) async {
    final oceanDir = Directory(oceanWorkspacePath);
    if (!oceanDir.existsSync()) {
      return;
    }

    // Normalize known org URLs once (e.g. "https://github.com/ggsuite").
    final orgs = OrganizationUtils.readOrganizations(oceanWorkspacePath);
    final orgUrls = orgs
        .map((o) => o.url.replaceAll(RegExp(r'/+$'), '').toLowerCase())
        .toSet();

    // Known org names, used to map npm scopes (`@<org>/<name>`) back to a
    // cloneable repository in a known organization.
    final orgNames = orgs.map((o) => o.name.toLowerCase()).toSet();

    // Cache pub.dev lookups across the fixpoint loop.
    final hostedLookupCache = <String, String?>{};

    final ticketDirs = RepoFolderResolver.repoDirs(ticketPath);
    // A repo cloned for a ticket repo joins the closure: its deps count too.
    final seeds = <String>{...requestedRepoNames, ...extraSeeds};

    while (true) {
      final existingDirs = RepoFolderResolver.repoDirs(oceanWorkspacePath);

      // Known names: folder basenames plus *every* name the manifests declare
      // — a repository that is a Dart and an npm package at once is one
      // repository under two names, and a dependency may be written either
      // way. The whole ocean contributes here: a dependency that is already
      // checked out somewhere must not be cloned again, whether this ticket
      // reaches it or not.
      final knownPackages = <String>{};
      for (final dir in existingDirs) {
        knownPackages.add(path.basename(dir.path));
        knownPackages.addAll(RepoFolderResolver.packageNames(dir));
      }

      final closure = _dependencyClosure(seeds);

      if (fetch) {
        final pending = closure
            .where((dir) => !updated.contains(dir.path))
            .toList();
        await _repoFreshness.updateAll(
          ggLog: ggLog,
          directories: pending,
          workspacePath: oceanWorkspacePath,
          // The repos copied into the ticket below need the tags as well;
          // fetched here, they are not fetched a second time there.
          mirrorTags: true,
          onUpToDate: (dir) =>
              _oceanReposOnRemoteState.add(path.canonicalize(dir.path)),
        );
        updated.addAll(pending.map((dir) => dir.path));
      }

      // Plan: depName -> the dependency and the manifest that declared it.
      final plan = <String, _PlannedDep>{};

      // The scan below asks pub.dev about every hosted dependency the ocean
      // does not hold — dozens of third-party packages. Asked one by one
      // they are what a run waits for; asked at once they are not.
      await _lookUpHostedDependencies(
        repoDirs: [...closure, ...ticketDirs],
        knownPackages: knownPackages,
        cache: hostedLookupCache,
      );

      for (final repoDir in [...closure, ...ticketDirs]) {
        final pubspecPath = path.join(repoDir.path, 'pubspec.yaml');

        Future<void> scan(Map<String, Dependency> deps) async {
          for (final entry in deps.entries) {
            final depName = entry.key;
            if (knownPackages.contains(depName) || plan.containsKey(depName)) {
              continue;
            }
            final dep = entry.value;
            if (dep is GitDependency) {
              // helper falls back to org URLs
              plan[depName] = _PlannedDep(
                targetArg: depName,
                declaredAs: depName,
                manifestPath: pubspecPath,
              );
            } else if (dep is HostedDependency) {
              // The repo URL pub.dev names, looked up for all hosted
              // dependencies at once above; accept only known-org URLs.
              final repoUrl = hostedLookupCache[depName];
              if (repoUrl == null || repoUrl.isEmpty) {
                continue;
              }
              final normalized = repoUrl
                  .replaceAll(RegExp(r'/+$'), '')
                  .toLowerCase();
              final inKnownOrg = orgUrls.any((o) => normalized.startsWith(o));
              if (!inKnownOrg) {
                continue;
              }
              plan[depName] = _PlannedDep(
                targetArg: repoUrl,
                declaredAs: depName,
                manifestPath: pubspecPath,
              );
            }
          }
        }

        // Dart: scan pubspec.yaml dependencies.
        final pubspecFile = File(pubspecPath);
        if (pubspecFile.existsSync()) {
          Pubspec? parsed;
          try {
            parsed = Pubspec.parse(pubspecFile.readAsStringSync());
          } catch (_) {
            parsed = null; // skip unparseable pubspec
          }
          if (parsed != null) {
            await scan(parsed.dependencies);
            await scan(parsed.devDependencies);
          }
        }

        // TypeScript: scan package.json for cross-language (npm) deps so a
        // bridge referenced only from the TypeScript side is cloned too.
        _planNpmDepsFromPackageJson(
          repoDir: repoDir,
          knownPackages: knownPackages,
          orgNames: orgNames,
          plan: plan,
        );
      }

      if (plan.isEmpty) {
        return;
      }

      bool addedAny = false;
      for (final entry in plan.entries) {
        final depName = entry.key;
        Directory? destDir = RepoFolderResolver.resolve(
          workspacePath: oceanWorkspacePath,
          repoName: depName,
        );
        if (destDir != null) {
          continue;
        }
        try {
          await addRepositoryHelper(
            targetArg: entry.value.targetArg,
            ggLog: ggLog,
            gitCloner: gitCloner,
            gitHubPlatform: gitHubPlatform,
            azureDevOpsPlatform: azureDevOpsPlatform,
            repoLists: _repoLists,
            workspacePath: oceanWorkspacePath,
            logIfAlreadyAdded: false,
            selectOrganization: _selectOrganization,
            failureHint: _missingDependencyHint(
              entry.value,
              orgs,
              fetched: fetch,
            ),
          );
        } catch (_) {
          // Swallow: addRepositoryHelper already logged the failure.
        }
        destDir = RepoFolderResolver.resolve(
          workspacePath: oceanWorkspacePath,
          repoName: depName,
        );
        if (destDir != null) {
          addedAny = true;
          seeds.add(depName);
        }
      }

      // No progress -> stop (e.g. remaining deps are unreachable).
      if (!addedAny) {
        return;
      }
    }
  }

  // ...........................................................................
  /// Clones every repository a known organization offers that the regular
  /// dependencies of the ticket repos and of [requestedRepoNames] reach but
  /// the ocean lacks — through the ocean, to a fixpoint — and returns the
  /// names of those now in the ocean with the last search report. A repo in
  /// [attempted] (lower case) is not tried again. See CLAUDE.md, »Cloning
  /// missing organization repos«.
  Future<({Set<String> cloned, MissingOceanReposReport report})>
  _cloneMissingOrgRepos({
    required GgLog ggLog,
    required Set<String> requestedRepoNames,
    required String ticketPath,
    required Set<String> attempted,
    required MissingOceanRepos missingOceanRepos,
  }) async {
    final cloned = <String>{};

    while (true) {
      final roots = <Directory>[
        for (final name in requestedRepoNames)
          ?RepoFolderResolver.resolve(
            workspacePath: oceanWorkspacePath,
            repoName: name,
          ),
      ];
      final report = await missingOceanRepos.find(
        oceanPath: oceanWorkspacePath,
        ticketPath: ticketPath,
        roots: roots,
      );
      final pending = report.missing
          .where((repo) => attempted.add(repo.repoName.toLowerCase()))
          .toList();

      if (pending.isEmpty) {
        return (cloned: cloned, report: report);
      }

      for (final repo in pending) {
        // One owner: its url leaves no question. Several: the plain name
        // lets addRepositoryHelper ask which organization is meant.
        final targetArg = repo.owners.length == 1
            ? repo.owners.single.repo.cloneUrl
            : repo.repoName;
        try {
          await addRepositoryHelper(
            targetArg: targetArg,
            ggLog: ggLog,
            gitCloner: gitCloner,
            gitHubPlatform: gitHubPlatform,
            azureDevOpsPlatform: azureDevOpsPlatform,
            repoLists: _repoLists,
            workspacePath: oceanWorkspacePath,
            logIfAlreadyAdded: false,
            selectOrganization: _selectOrganization,
          );
        } catch (e) {
          final report = cloneFailedReport(
            repoName: repo.repoName,
            url: repo.owners.first.repo.cloneUrl,
            dependency: repo.dependency,
            manifestPath: repo.manifestPath,
            error: plainError(e),
          );
          // An ssh problem carries its own next step; the generic guess
          // about access and network would only contradict it.
          (e is SshSetupException ? report.take(1) : report).forEach(ggLog);
        }
        if (RepoFolderResolver.resolve(
              workspacePath: oceanWorkspacePath,
              repoName: repo.repoName,
            ) !=
            null) {
          cloned.add(repo.repoName);
        }
      }
    }
  }

  // ...........................................................................
  /// Reports what keeps [report] from being complete — organizations that
  /// could not be listed, dependencies gg cannot see — with their probable
  /// causes and what to do.
  static void _reportIncompleteSearch(
    MissingOceanReposReport? report,
    GgLog ggLog,
  ) {
    if (report == null) {
      return;
    }
    for (final org in report.unchecked) {
      uncheckedOrganizationReport(org, report.failureOf(org)).forEach(ggLog);
    }
    for (final dependency in report.inaccessible) {
      inaccessibleDependencyReport(dependency).forEach(ggLog);
    }
  }

  // ...........................................................................
  /// The repositories of the ocean the names in [seeds] reach: themselves
  /// plus everything their manifests depend on, transitively.
  ///
  /// A dependency that resolves to no ocean folder is a third-party package or
  /// one that still has to be cloned; both are simply not part of the closure
  /// yet — the caller's fixpoint loop reaches them in a later round.
  List<Directory> _dependencyClosure(Set<String> seeds) {
    final visited = <String, Directory>{};
    final frontier = <String>[...seeds];

    while (frontier.isNotEmpty) {
      final name = frontier.removeLast();
      final dir = RepoFolderResolver.resolve(
        workspacePath: oceanWorkspacePath,
        repoName: name,
      );
      if (dir == null || visited.containsKey(dir.path)) {
        continue;
      }
      visited[dir.path] = dir;
      frontier.addAll(_declaredDependencyNames(dir));
    }

    final result = visited.values.toList();
    result.sort((a, b) => a.path.compareTo(b.path));
    return result;
  }

  // ...........................................................................
  /// Every dependency name the manifests of [repoDir] declare, across both
  /// languages.
  Iterable<String> _declaredDependencyNames(Directory repoDir) {
    final names = <String>{};

    final pubspecFile = File(path.join(repoDir.path, 'pubspec.yaml'));
    if (pubspecFile.existsSync()) {
      try {
        final pubspec = Pubspec.parse(pubspecFile.readAsStringSync());
        names.addAll(pubspec.dependencies.keys);
        names.addAll(pubspec.devDependencies.keys);
      } catch (_) {
        // An unparseable manifest contributes nothing — the repo it belongs
        // to still stays in the closure.
      }
    }

    final packageJsonFile = File(path.join(repoDir.path, 'package.json'));
    if (packageJsonFile.existsSync()) {
      try {
        final json = jsonDecode(
          packageJsonFile.readAsStringSync(),
        ) as Map<String, dynamic>;
        for (final section in ['dependencies', 'devDependencies']) {
          final deps = json[section];
          if (deps is Map<String, dynamic>) {
            names.addAll(deps.keys);
          }
        }
      } catch (_) {
        // See above.
      }
    }

    return names;
  }

  // ...........................................................................
  /// The explanation printed when a transitive dependency has no repository
  /// in any of the [orgs]. It names the dependency as the manifest writes it,
  /// the manifest itself, and the way out: a dependency whose package name
  /// does not match a repository name (a renamed or unpublished package) is a
  /// bug in that manifest, and `--no-transitive` adds the requested repos
  /// without touching the dependency graph while it is being fixed.
  ///
  /// The manifest was read from a checkout that had been brought to the state
  /// of its remote default branch first, so this is never an outdated local
  /// copy — unless
  /// `--no-fetch` skipped that step, which the report then says.
  String _missingDependencyHint(
    _PlannedDep dep,
    List<Organization> orgs, {
    required bool fetched,
  }) {
    final orgNames = orgs.map((o) => o.name).join(', ');
    final provenance = fetched
        ? 'That manifest is on the state of origin/<default branch>, so the '
              'dependency itself is wrong.\n'
        : 'The manifest was not refreshed (--no-fetch), so it may simply be '
              'outdated.\n';

    return cError(
      'The dependency "${dep.declaredAs}" is not available: no repository '
      'of that name exists in the known organizations ($orgNames).\n'
      'It is declared in: ${dep.manifestPath}\n'
      '${provenance}Fix the dependency there - the package was probably '
      'renamed or is not published yet.\n'
      'To add the repositories without resolving their dependencies, run '
      'the command again with --no-transitive.',
    );
  }

  // ...........................................................................
  /// Adds the scoped npm dependencies of [repoDir]'s `package.json` to [plan]
  /// when their scope maps to a known organization in [orgNames].
  ///
  /// This is what makes the transitive clone cross-language: a bridge repo
  /// that is only referenced from a TypeScript package (via its npm name,
  /// e.g. `@tssuite/gg-bridge-dart-typescript`) still gets cloned into the
  /// ocean. The bare package name is used as target so that
  /// [addRepositoryHelper] resolves it against the known organization URLs.
  void _planNpmDepsFromPackageJson({
    required Directory repoDir,
    required Set<String> knownPackages,
    required Set<String> orgNames,
    required Map<String, _PlannedDep> plan,
  }) {
    final packageJsonPath = path.join(repoDir.path, 'package.json');
    final packageJsonFile = File(packageJsonPath);
    if (!packageJsonFile.existsSync()) {
      return;
    }

    Map<String, dynamic> json;
    try {
      final decoded = jsonDecode(packageJsonFile.readAsStringSync());
      if (decoded is! Map<String, dynamic>) {
        return;
      }
      json = decoded;
    } catch (_) {
      return; // skip unparseable package.json
    }

    void scanSection(String section) {
      final deps = json[section];
      if (deps is! Map<String, dynamic>) {
        return;
      }
      for (final fullName in deps.keys) {
        // Only scoped deps (`@org/name`) can be mapped back to an org.
        if (!fullName.startsWith('@')) {
          continue;
        }
        final slash = fullName.indexOf('/');
        if (slash <= 1 || slash == fullName.length - 1) {
          continue;
        }
        final scope = fullName.substring(1, slash).toLowerCase();
        if (!orgNames.contains(scope)) {
          continue;
        }
        final bareName = fullName.substring(slash + 1);
        if (knownPackages.contains(bareName) || plan.containsKey(bareName)) {
          continue;
        }
        // Bare name: addRepositoryHelper falls back to known org URLs.
        plan[bareName] = _PlannedDep(
          targetArg: bareName,
          declaredAs: fullName,
          manifestPath: packageJsonPath,
        );
      }
    }

    scanSection('dependencies');
    scanSection('devDependencies');
  }

  // ...........................................................................
  /// Find a node by package name in the dependency graph.
  Node? findNode({
    required String packageName,
    required Map<String, Node> nodes,
  }) {
    if (nodes.isEmpty) {
      return null;
    }
    Node? node = nodes[packageName];
    if (node != null) {
      return node;
    }
    for (final Node n in nodes.values) {
      // Match by primary name or any cross-language alias (Dart name, npm
      // name, directory name), so a repo can be requested under any of them.
      if (n.name == packageName || n.aliases.contains(packageName)) {
        return n;
      }
      final Node? foundNode = findNode(
        packageName: packageName,
        nodes: n.dependencies,
      );
      if (foundNode != null) {
        return foundNode;
      }
    }
    return null;
  }

  /// Copies [repoNames] from the ocean into the ticket at [ticketPath], up to
  /// [maxParallel] at once, and returns what became of each; status via
  /// [reportLog], verbose via [ggLog].
  Future<Map<String, _CopyOutcome>> _copyReposToTicket({
    required String ticketPath,
    required Set<String> repoNames,
    required Map<String, String> repoUrls,
    required GgLog ggLog,
    required GgLog reportLog,
    int? maxParallel,
  }) async {
    // Each copy starts with a fetch: as many as a remote takes at once.
    maxParallel ??= gg.GgParallelism.network;
    final queue = repoNames.toList();
    final outcomes = <String, _CopyOutcome>{};
    var nextIndex = 0;

    Future<void> worker() async {
      while (true) {
        final int index;
        if (nextIndex >= queue.length) {
          return;
        }
        index = nextIndex++;
        final repoName = queue[index];
        final outcome = outcomes[repoName] = await _copyRepoToTicket(
          repoName: repoName,
          repoUrl: repoUrls[repoName],
          ticketPath: ticketPath,
          ggLog: ggLog,
        );
        // A refused repo is reported once all of them are in place.
        if (outcome.ticketDir != null) {
          reportLog(cDetail('  ✓ $repoName'));
        } else if (outcome.refusal == null) {
          reportLog(cError('  ✗ $repoName not found in ocean.'));
        }
      }
    }

    final workers = <Future<void>>[
      for (var i = 0; i < maxParallel && i < queue.length; i++) worker(),
    ];

    await Future.wait(workers);
    return outcomes;
  }

  /// Copies the repository from the ocean to the [ticketPath], unless
  /// [_refusalToCopy] refuses it; [_copyAndLocalize] localizes and installs
  /// once all repos are in place.
  Future<_CopyOutcome> _copyRepoToTicket({
    required String repoName,
    required String? repoUrl,
    required String ticketPath,
    required GgLog ggLog,
  }) async {
    // A repo the user addressed by url is looked up by that url: two
    // organizations can own a repository of this name, and the name alone
    // would always find the same one of them.
    final srcDir =
        (repoUrl == null
            ? null
            : RepoFolderResolver.resolveByRemoteUrl(
                workspacePath: oceanWorkspacePath,
                repoUrl: repoUrl,
              )) ??
        RepoFolderResolver.resolve(
          workspacePath: oceanWorkspacePath,
          repoName: repoName,
        );
    if (srcDir == null) {
      ggLog(cError('Repository $repoName not found in ocean.'));
      return _CopyOutcome();
    }

    // The ticket holds its repos flat — it only falls back to an organization
    // folder when the name is already taken by a repo of another one.
    final destDir = Directory(
      RepoFolderResolver.ticketDestination(
        ticketPath: ticketPath,
        repoUrl: RepoFolderResolver.remoteUrl(srcDir) ?? '',
        // The folder name of the ocean copy, not the requested name: for a
        // cross-language bridge repo the package name differs from it, and
        // the ticket keeps the name the repository has on disk.
        repoName: path.basename(srcDir.path),
      ),
    );
    final refusal = _refusalToCopy(
      repoName: repoName,
      srcDir: srcDir,
      destDir: destDir,
      ticketPath: ticketPath,
    );
    if (refusal != null) {
      return _CopyOutcome(refusal: refusal);
    }
    if (destDir.existsSync() && destDir.listSync().isNotEmpty) {
      ggLog(darkGray('$repoName already exists in ticket workspace.'));
      return _CopyOutcome(ticketDir: destDir);
    }

    await _prepareOceanRepositoryForCopy(
      repoDir: srcDir,
      repoName: repoName,
      ggLog: ggLog,
    );

    // Copy from ocean into ticket -------------------------------------------
    await copyDirectory(srcDir, destDir);

    final String ticketName = path.basename(ticketPath);

    // Checkout a branch named as the ticket ----------------------------------
    try {
      await gitCloner.checkoutBranch(ticketName, destDir.path);
    } catch (e) {
      ggLog(cError('Failed to checkout branch $ticketName: $e'));
    }

    ggLog(cDetail('Added repository $repoName to ticket workspace.'));
    return _CopyOutcome(ticketDir: destDir, copiedDir: destDir);
  }

  /// Prepares the ocean repository state before copying it into a ticket.
  Future<void> _prepareOceanRepositoryForCopy({
    required Directory repoDir,
    required String repoName,
    required GgLog ggLog,
  }) async {
    await _throwIfOceanRepoIsDirty(
      repoDir: repoDir,
      repoName: repoName,
      ggLog: ggLog,
    );
    // A repo this run brought to its remote state a moment ago — branches,
    // tags and default branch — is not fetched again.
    if (_oceanReposOnRemoteState.contains(path.canonicalize(repoDir.path))) {
      ggLog(darkGray('$repoName in ocean was fetched by this run already.'));
    } else {
      await _gitFetch(repoDir: repoDir, repoName: repoName, ggLog: ggLog);
    }
    await _gitResetHardToOriginDefault(
      repoDir: repoDir,
      repoName: repoName,
      ggLog: ggLog,
    );

    // The runtime progress of a publish (.gg/gg-publish.json) is gitignored,
    // so the reset above never removes it. It records the progress of a
    // publish of ANOTHER branch and must not linger in the ocean —
    // and never reach a ticket copy (copyDirectory skips it too).
    final stalePublishProgress = File(
      path.join(repoDir.path, '.gg', 'gg-publish.json'),
    );
    if (stalePublishProgress.existsSync()) {
      stalePublishProgress.deleteSync();
      ggLog(
        cWarn(
          'Removed stale publish progress '
          '(.gg/gg-publish.json) in $repoName.',
        ),
      );
    }
  }

  /// Throws when the ocean copy of [repoName] carries uncommitted changes.
  ///
  /// The preparation below runs `git reset --hard origin/<default branch>`,
  /// which would
  /// throw away every modification the user made in the ocean
  /// without a trace. So a dirty repo stops the `add` instead: the user has
  /// to commit, stash or revert the changes first. Untracked files survive
  /// the reset and are therefore not counted as dirty.
  Future<void> _throwIfOceanRepoIsDirty({
    required Directory repoDir,
    required String repoName,
    required GgLog ggLog,
  }) async {
    final result = await processRunner(
      'git',
      <String>['status', '--porcelain', '--untracked-files=no'],
      workingDirectory: repoDir.path,
      runInShell: true,
    );

    // A folder git cannot report on (e.g. no repository at all) has no
    // changes that could be lost — the failure is logged and the following
    // steps report it as well.
    if (result.exitCode != 0) {
      ggLog(
        cError(
          'Failed to execute git status in $repoName in ocean: '
          '${result.stderr}',
        ),
      );
      return;
    }

    final changes = const LineSplitter()
        .convert('${result.stdout}')
        .where((l) => l.trim().isNotEmpty)
        .toList();

    if (changes.isEmpty) {
      return;
    }

    ggLog(
      cError(
        'The repository $repoName in the ocean has uncommitted '
        'changes:',
      ),
    );
    for (final change in changes) {
      ggLog(cError('  $change'));
    }
    ggLog(
      cAction(
        'Commit, stash or revert them before running "gg do add" — '
        'otherwise they would be lost.',
      ),
    );

    throw Exception(cError('Repository $repoName in the ocean is not clean'));
  }

  /// Runs a single git command in [repoDir] and logs success/failure. A
  /// command that talks to the remote names itself with [networkCommand]
  /// (`git fetch`): it is retried when the remote drops the connection, and
  /// the retry notice calls it by that name.
  Future<ProcessResult> _runGit({
    required Directory repoDir,
    required List<String> arguments,
    required String successMessage,
    required String failureLabel,
    required GgLog ggLog,
    String? networkCommand,
  }) async {
    Future<ProcessResult> run() => processRunner(
      'git',
      arguments,
      workingDirectory: repoDir.path,
      runInShell: true,
    );
    final result = networkCommand != null
        ? await _gitRetry.run(run, ggLog: ggLog, description: networkCommand)
        : await run();

    if (result.exitCode != 0) {
      ggLog(cError('Failed to execute $failureLabel: ${result.stderr}'));
      if (networkCommand != null) {
        _logSshHint(repoDir, '${result.stderr}', ggLog);
      }
    } else {
      ggLog(darkGray(successMessage));
    }
    return result;
  }

  /// Logs what to do when [stderr] of a network git command in [repoDir]
  /// shows that ssh is not set up for the host of its `origin` — once per
  /// host and run: the fetch, set-head and tag calls of every repository of
  /// that host fail alike.
  void _logSshHint(Directory repoDir, String stderr, GgLog ggLog) {
    final url = RepoFolderResolver.remoteUrl(repoDir) ?? '';
    final hint = SshHostKeys.setupHint(url, stderr);
    if (hint != null &&
        _sshHintedScopes.add(SshHostKeys.hintScope(url, stderr))) {
      ggLog(cAction(hint));
    }
  }

  /// What the ssh hints logged in this run were about, see
  /// [SshHostKeys.hintScope].
  final _sshHintedScopes = <String>{};

  /// Brings what [repoDir] knows about its remote to the state of the remote:
  /// the remote-tracking branches, the tags and `origin/HEAD`.
  ///
  /// One fetch does all of it (gg_git's [Fetch.arguments]): it prunes the
  /// branches and tags the remote dropped and moves the tags the remote
  /// moved, so the tags are the remote's afterwards — what deleting every
  /// local tag and fetching them again used to do with three connections.
  ///
  /// `origin/HEAD` matters for the reset that follows: it lands on the branch
  /// the remote declares as its default today — not on the one it declared
  /// when the repository was cloned, and a checkout built with `git init` +
  /// `git remote add` does not record one at all. A git that can do so
  /// updates it while it fetches; an older one is asked with
  /// `git remote set-head origin --auto` afterwards. Offline that call fails
  /// like the fetch does; both are reported and the run goes on with what
  /// the checkout already knows.
  Future<void> _gitFetch({
    required Directory repoDir,
    required String repoName,
    required GgLog ggLog,
  }) async {
    final (major, minor) = GitVersion.followRemoteHead;
    final followRemoteHead = await _gitVersion.isAtLeast(major, minor);

    await _runGit(
      repoDir: repoDir,
      arguments: Fetch.arguments(
        mirrorTags: true,
        followRemoteHead: followRemoteHead,
      ),
      successMessage: 'Executed git fetch in $repoName in ocean.',
      failureLabel: 'git fetch in $repoName in ocean',
      ggLog: ggLog,
      // Without the options: the retry notice names what is repeated.
      networkCommand: 'git fetch',
    );
    if (followRemoteHead) {
      return;
    }

    final setHead = await _gitRetry.run(
      () => processRunner(
        'git',
        <String>['remote', 'set-head', 'origin', '--auto'],
        workingDirectory: repoDir.path,
        runInShell: true,
      ),
      ggLog: ggLog,
      description: 'git remote set-head origin --auto',
    );
    if (setHead.exitCode != 0) {
      ggLog(
        cWarn(
          'Could not refresh origin/HEAD in $repoName in ocean: '
          '${setHead.stderr}',
        ),
      );
    } else {
      ggLog(darkGray('Refreshed origin/HEAD in $repoName in ocean.'));
    }
  }

  /// Runs `git reset --hard origin/<default branch>` in [repoDir].
  ///
  /// The branch is whatever the remote declares as its default — `develop`
  /// for a repository that never had a `main`. A repository that declares no
  /// default branch and has neither `main` nor `master` cannot be brought to
  /// a remote state at all, so the add stops here instead of copying a
  /// checkout of unknown age.
  Future<void> _gitResetHardToOriginDefault({
    required Directory repoDir,
    required String repoName,
    required GgLog ggLog,
  }) async {
    final branch = await _defaultBranch.get(directory: repoDir, ggLog: ggLog);
    if (branch.isEmpty) {
      throw Exception(
        cError(
          'Repository $repoName in the ocean has no default branch: '
          'origin/HEAD is not set and neither main nor master exists. '
          'Cannot reset it to the state of its remote.',
        ),
      );
    }

    await _runGit(
      repoDir: repoDir,
      arguments: <String>['reset', '--hard', 'origin/$branch'],
      successMessage:
          'Executed git reset --hard origin/$branch in '
          '$repoName in ocean.',
      failureLabel: 'git reset --hard origin/$branch in $repoName in ocean',
      ggLog: ggLog,
    );
  }

  /// Writes the ticket description next to the repos. It is overwritten on
  /// every `do add`, keeping the repo list current, and it stays local: no
  /// repo carries it, so it is never committed and never pushed.
  ///
  /// [nodes] are the repositories of the ticket in processing order.
  Future<void> _writeTicketJson({
    required Directory ticketDir,
    required List<Node> nodes,
    required GgLog ggLog,
  }) async {
    if (nodes.isEmpty) {
      ggLog(cWarn('⚠️ No repos in this ticket'));
      return;
    }

    final repoDirs = nodes.map((n) => n.directory).toList();
    writeTicketJson(
      ticketDir,
      buildTicketJson(ticketDir: ticketDir, repoDirs: repoDirs),
    );
  }

  /// Brings the references between all ticket repos in sync (sorted order)
  /// and commits what gg changed since [baseline]; the user's own changes
  /// stay uncommitted.
  ///
  /// Only the repos that need it are localized and resolved: the ones in
  /// [copiedDirs], never resolved in the ticket, the ones a new repo put out
  /// of sync, and the ones whose last resolution failed or never ran (see
  /// [repoDependenciesOutdated]) — which keeps an interrupted run healing
  /// with the next one. Resolving every repo on every call would make adding
  /// repos one by one quadratic — each resolution contacts the remote of
  /// every git dependency the lock file does not cover yet.
  Future<void> _localizeTicket({
    required Directory ticketDir,
    required List<Node> nodes,
    required Map<String, RepoBaseline> baseline,
    required Set<String> copiedDirs,
    required GgLog ggLog,
  }) async {
    await _writeTicketJson(ticketDir: ticketDir, nodes: nodes, ggLog: ggLog);
    if (nodes.isEmpty) {
      return;
    }

    final copied = copiedDirs.map(path.canonicalize).toSet();
    final outOfSync = (await _ticketLocalizer.outOfSync(nodes)).toSet();
    final repos = [
      for (final node in nodes)
        if (copied.contains(path.canonicalize(node.directory.path)) ||
            outOfSync.contains(node) ||
            repoDependenciesOutdated(node.directory))
          node,
    ];

    // Commits the repos localized before a failing one all the same — and
    // the config files gg wrote into the others.
    await _ticketLocalizer.localizeAndCommit(
      repos: repos,
      repoDirs: RepoFolderResolver.repoDirs(ticketDir.path),
      baseline: baseline,
      ggLog: ggLog,
      // Shown also without --verbose: the repo does not build until fixed.
      installErrorLog: this.ggLog,
      // Only the repos copied now are clean ocean code: record them.
      recordStateFor: copiedDirs,
    );

    final ticketName = path.basename(ticketDir.path);
    ggLog('✓ Localized the references of all repos in ticket $ticketName.');
  }

  /// Rewrites the VS Code `.code-workspace` file for the given [ticketDir]
  /// with one folder entry per ticket repository of [nodes].
  void _rewriteCodeWorkspace({
    required Directory ticketDir,
    required List<Node> nodes,
  }) {
    // The entries are relative to the ticket root, so a repo inside an
    // organization folder is listed as `<org>/<repo>`.
    final folderPaths = <String>{
      for (final node in nodes)
        RepoFolderResolver.relativePath(
          workspacePath: ticketDir.path,
          repoDir: node.directory,
        ),
    };

    writeCodeWorkspaceFile(ticketDir, folderPaths.toList());
  }

  /// Writes all project configuration files that depend on the set of
  /// repositories in a ticket, such as the VS Code workspace and
  /// `.gitattributes`.
  ///
  /// Also removes the obsolete `gg`-generated pre-push hook from every repo of
  /// the ticket. `gg` no longer installs git hooks — pushing to `main` is
  /// blocked by the remote and merges go through pull requests — but a hook
  /// installed by an older `gg do add` survives in checkouts and would keep
  /// running on every push.
  ///
  /// Also drops the lock file entries from every repo's `.gitignore`
  /// (`ensureLockFilesNotIgnored`). A lock file belongs into git, and while it
  /// is ignored, every background `pub get` rewrites a file the checks cannot
  /// see. Running it here migrates a repository the first time it enters a
  /// ticket; the `#gg:` commit that follows picks the lock file up.
  Future<void> _writeProjectConfigFiles({
    required Directory ticketDir,
    required List<Node> nodes,
    required GgLog ggLog,
  }) async {
    _rewriteCodeWorkspace(ticketDir: ticketDir, nodes: nodes);

    for (final node in nodes) {
      removeLegacyGitHooks(repoDir: node.directory, ggLog: ggLog);
      ensureLockFilesNotIgnored(repoDir: node.directory, ggLog: ggLog);
    }

    await installGitattributes(
      directory: ticketDir,
      ggLog: ggLog,
      nodes: nodes,
      processRunner: processRunner,
    );
  }
}
