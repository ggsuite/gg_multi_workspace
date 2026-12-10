@Timeout(Duration(minutes: 2))
library;

// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_workspace/src/backend/git_handler.dart';
import 'package:gg_multi_workspace/src/commands/do/upgrade/ocean.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

class MockGitCloner extends Mock implements GitHandler {}

class MockGitHubPlatform extends Mock implements GitHubPlatform {}

class MockAzureDevOpsPlatform extends Mock implements AzureDevOpsPlatform {}

void main() {
  group('UpdateOceanCommand', () {
    late Directory tempDir;
    late String oceanPath;
    late MockGitCloner gitCloner;
    late MockGitHubPlatform gitHub;
    late MockAzureDevOpsPlatform azure;
    final messages = <String>[];

    void ggLog(String message) => messages.add(rmControls(message));

    // .........................................................................
    /// Creates `<ocean>/<org>/<repo>` with a git remote pointing at [url],
    /// or `<parent>/<repo>` when a [parent] is given.
    Directory createRepo(
      String org,
      String repo,
      String url, {
      String? parent,
    }) {
      final dir = Directory(
        path.join(parent ?? path.join(oceanPath, org), repo),
      )..createSync(recursive: true);
      Directory(path.join(dir.path, '.git')).createSync();
      File(path.join(dir.path, '.git', 'config')).writeAsStringSync(
        '[remote "origin"]\n\turl = $url\n\tfetch = +refs/heads/*\n',
      );
      return dir;
    }

    // .........................................................................
    /// Runs git in [dir] and throws when it fails.
    Future<String> git(Directory dir, List<String> args) async {
      final result = await Process.run('git', args, workingDirectory: dir.path);
      if (result.exitCode != 0) {
        throw Exception('git ${args.join(' ')}: ${result.stderr}');
      }
      return result.stdout.toString().trim();
    }

    // .........................................................................
    void writeOrganizations(String json) {
      File(path.join(oceanPath, '.organizations')).writeAsStringSync(json);
      OrganizationUtils.clearCache();
    }

    // .........................................................................
    Future<void> run(List<String> args, {String command = 'ocean'}) async {
      final runner = CommandRunner<void>('test', 'UpdateOceanCommand Test')
        ..addCommand(
          UpdateOceanCommand(
            ggLog: ggLog,
            rootPath: tempDir.path,
            gitCloner: gitCloner,
            gitHubPlatform: gitHub,
            azureDevOpsPlatform: azure,
          ),
        );
      await runner.run([command, ...args]);
    }

    // .........................................................................
    Repository ghRepo(String org, String name) => Repository(
      name: name,
      httpsUrl: 'https://github.com/$org/$name',
      sshUrl: 'git@github.com:$org/$name.git',
    );

    setUp(() {
      messages.clear();
      OrganizationUtils.clearCache();
      gitCloner = MockGitCloner();
      gitHub = MockGitHubPlatform();
      azure = MockAzureDevOpsPlatform();
      when(() => gitCloner.cloneRepo(any(), any())).thenAnswer((_) async {});
      when(() => gitCloner.setOriginUrl(any(), any())).thenAnswer((_) async {});

      tempDir = Directory.systemTemp.createTempSync('update_ocean_test');
      oceanPath = path.join(tempDir.path, ggMultiOceanFolder);
      Directory(oceanPath).createSync(recursive: true);
      writeOrganizations(
        '[{"id":"1","name":"ggsuite","url":"https://github.com/ggsuite/"}]',
      );
    });

    tearDown(() {
      OrganizationUtils.clearCache();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    // .........................................................................
    test('describes itself', () {
      final command = UpdateOceanCommand(ggLog: ggLog, rootPath: tempDir.path);
      expect(command.name, 'ocean');
      expect(command.aliases, [
        'master',
      ], reason: 'The former command name must keep working as an alias.');
      expect(
        command.description,
        'Sync the ocean with the registered organizations',
      );
    });

    // .........................................................................
    test('still answers to the legacy alias »master«', () async {
      createRepo('ggsuite', 'gg_one', 'git@github.com:ggsuite/gg_one.git');
      when(() => gitHub.fetchOrgRepos('ggsuite'))
          .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_one')]);

      await run([], command: 'master');

      expect(messages.join('\n'), contains('The ocean is up to date'));
    });

    // .........................................................................
    group('adds repositories', () {
      test('that the organization has and ocean lacks', () async {
        createRepo('ggsuite', 'gg_one', 'git@github.com:ggsuite/gg_one.git');
        when(() => gitHub.fetchOrgRepos('ggsuite')).thenAnswer(
          (_) async => [ghRepo('ggsuite', 'gg_one'), ghRepo('ggsuite', 'gg')],
        );

        await run([]);

        verify(
          () => gitCloner.cloneRepo(
            'git@github.com:ggsuite/gg.git',
            path.join(oceanPath, 'ggsuite', 'gg'),
          ),
        ).called(1);
        expect(messages, contains('✓ Adding ggsuite/gg'));
        expect(
          messages.last,
          contains('1 added, 0 moved to the trash, 1 organization(s)'),
        );
      });

      test('but leaves the ones already present alone', () async {
        createRepo('ggsuite', 'gg_one', 'git@github.com:ggsuite/gg_one.git');
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_one')]);

        await run([]);

        verifyNever(() => gitCloner.cloneRepo(any(), any()));
        expect(messages.last, contains('ocean is up to date'));
      });

      test('matching by remote url, not by folder name', () async {
        // The folder carries the package name, the remote the repo name.
        createRepo(
          'ggsuite',
          'gg_one_pkg',
          'git@github.com:ggsuite/gg_one.git',
        );
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_one')]);

        await run([]);

        verifyNever(() => gitCloner.cloneRepo(any(), any()));
      });
    });

    // .........................................................................
    group('removes repositories', () {
      test('that the organization does not offer anymore', () async {
        final gone = createRepo(
          'ggsuite',
          'gg_gone',
          'git@github.com:ggsuite/gg_gone.git',
        );
        createRepo('ggsuite', 'gg_one', 'git@github.com:ggsuite/gg_one.git');
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_one')]);

        await run([]);

        expect(gone.existsSync(), isFalse);
        expect(
          Directory(
            path.join(
              tempDir.path,
              ggMultiTrashFolder,
              ggMultiOceanFolder,
              'ggsuite',
              'gg_gone',
            ),
          ).existsSync(),
          isTrue,
        );
        expect(messages, contains('🗑️ Moving ggsuite/gg_gone to the trash'));
        expect(messages.last, contains('0 added, 1 moved to the trash'));
      });

      test(
        'and drops the organization folder that lost its last repo',
        () async {
          createRepo('other', 'lonely', 'git@github.com:other/lonely.git');
          writeOrganizations(
            '[{"id":"1","name":"other","url":"https://github.com/other/"}]',
          );
          when(() => gitHub.fetchOrgRepos('other')).thenAnswer((_) async => []);

          await run([]);

          expect(
            Directory(path.join(oceanPath, 'other')).existsSync(),
            isFalse,
          );
        },
      );

      test('but never one whose remote url is missing', () async {
        final noGit = Directory(path.join(oceanPath, 'ggsuite', 'no_remote'))
          ..createSync(recursive: true);
        File(path.join(noGit.path, 'pubspec.yaml'))
            .writeAsStringSync('name: no_remote\n');
        when(() => gitHub.fetchOrgRepos('ggsuite')).thenAnswer((_) async => []);

        await run([]);

        expect(noGit.existsSync(), isTrue);
      });

      test('but never one whose remote url cannot be parsed', () async {
        final weird = createRepo('ggsuite', 'weird', 'not-a-url');

        when(() => gitHub.fetchOrgRepos('ggsuite')).thenAnswer((_) async => []);

        await run([]);

        expect(weird.existsSync(), isTrue);
      });

      test('but never one of an unregistered organization', () async {
        final foreign = createRepo(
          'foreign',
          'repo',
          'git@github.com:foreign/repo.git',
        );
        when(() => gitHub.fetchOrgRepos('ggsuite')).thenAnswer((_) async => []);

        await run([]);

        expect(foreign.existsSync(), isTrue);
      });
    });

    // .........................................................................
    group('renamed repositories', () {
      // The package is named either like the repository or differently —
      // the first makes the folder of the former name findable by the new
      // name, the second does not.
      for (final package in ['xyz', 'aud_xyz']) {
        /// Writes a pubspec into [dir] that declares `ggsuite/<repo>`.
        void declare(Directory dir, String repo) {
          dir.createSync(recursive: true);
          File(path.join(dir.path, 'pubspec.yaml')).writeAsStringSync(
            'name: $package\nversion: 1.0.0\n'
            'repository: https://github.com/ggsuite/$repo\n',
          );
        }

        test('end up under the new name after a single run '
            '(package $package)', () async {
          // The folder of the former name still has its former remote, but
          // its content — refreshed through GitHub's redirect — already
          // declares the new name.
          final former = createRepo(
            'ggsuite',
            'abc',
            'git@github.com:ggsuite/abc.git',
          );
          declare(former, 'xyz');
          when(() => gitHub.fetchOrgRepos('ggsuite'))
              .thenAnswer((_) async => [ghRepo('ggsuite', 'xyz')]);
          when(() => gitCloner.cloneRepo(any(), any())).thenAnswer((inv) async {
            declare(Directory(inv.positionalArguments[1] as String), 'xyz');
          });

          await run([]);

          expect(
            Directory(path.join(oceanPath, 'ggsuite', 'xyz')).existsSync(),
            isTrue,
          );
          expect(former.existsSync(), isFalse);
          expect(
            Directory(
              path.join(
                tempDir.path,
                ggMultiTrashFolder,
                ggMultiOceanFolder,
                'ggsuite',
                'abc',
              ),
            ).existsSync(),
            isTrue,
          );
          expect(
            messages,
            contains(
              '🗑️ Moving ggsuite/abc to the trash: '
              'it is xyz under a former name.',
            ),
          );
          expect(
            messages.last,
            contains('1 added, 1 moved to the trash, 1 organization(s)'),
          );
        });
      }
    });

    // .........................................................................
    group('azure organizations', () {
      test('are fetched with their project', () async {
        writeOrganizations(
          '[{"id":"1","name":"acme","project_name":"proj",'
          '"url":"https://ssh.dev.azure.com:v3/acme/proj/"}]',
        );
        when(() => azure.fetchOrgRepos('acme', project: 'proj'))
            .thenAnswer((_) async => []);

        await run([]);

        verify(() => azure.fetchOrgRepos('acme', project: 'proj')).called(1);
      });

      test(
        'never touch the repos of another project of the same account',
        () async {
          writeOrganizations(
            '[{"id":"1","name":"acme","project_name":"proj",'
            '"url":"https://ssh.dev.azure.com:v3/acme/proj/"}]',
          );
          final other = createRepo(
            'other_project',
            'repo',
            'https://dev.azure.com/acme/other_project/_git/repo',
          );
          when(() => azure.fetchOrgRepos('acme', project: 'proj'))
              .thenAnswer((_) async => []);

          await run([]);

          expect(other.existsSync(), isTrue);
        },
      );
    });

    // .........................................................................
    group('switches GitHub https remotes to ssh', () {
      late Directory oceanRepo;
      late Directory ticketRepo;

      setUp(() {
        oceanRepo = createRepo(
          'ggsuite',
          'gg_one',
          'https://github.com/ggsuite/gg_one.git',
        );
        createRepo('ggsuite', 'gg', 'git@github.com:ggsuite/gg.git');

        final ticket = path.join(tempDir.path, 'my_ticket');
        Directory(ticket).createSync();
        File(path.join(ticket, 'ticket.json')).writeAsStringSync('{}');
        ticketRepo = createRepo(
          'ggsuite',
          'gg_one',
          'https://github.com/ggsuite/gg_one',
          parent: ticket,
        );

        when(() => gitHub.fetchOrgRepos('ggsuite')).thenAnswer(
          (_) async => [ghRepo('ggsuite', 'gg_one'), ghRepo('ggsuite', 'gg')],
        );
      });

      test('in the ocean and in the tickets', () async {
        await run([]);

        verify(
          () => gitCloner.setOriginUrl(
            oceanRepo.path,
            'git@github.com:ggsuite/gg_one.git',
          ),
        ).called(1);
        verify(
          () => gitCloner.setOriginUrl(
            ticketRepo.path,
            'git@github.com:ggsuite/gg_one.git',
          ),
        ).called(1);
        verifyNoMoreInteractions(gitCloner);
        expect(
          messages.first,
          '✓ Switched the remotes of 2 repo(s) from https to ssh',
        );
      });

      test('reading the url of origin, not of another remote', () async {
        File(path.join(oceanRepo.path, '.git', 'config')).writeAsStringSync(
          '[remote "upstream"]\n\turl = https://github.com/other/gg_one\n'
          '[remote "origin"]\n\turl = git@github.com:ggsuite/gg_one.git\n',
        );

        await run([]);

        verifyNever(() => gitCloner.setOriginUrl(oceanRepo.path, any()));
        expect(messages.first, contains('remotes of 1 repo(s)'));
      });

      test('but only reports them on a dry run', () async {
        await run(['--dry-run']);

        verifyNever(() => gitCloner.setOriginUrl(any(), any()));
        expect(
          messages.first,
          '✓ Would switch the remotes of 2 repo(s) from https to ssh',
        );
      });

      test('reporting a remote it cannot change and going on', () async {
        when(() => gitCloner.setOriginUrl(ticketRepo.path, any()))
            .thenThrow(Exception('locked'));

        await run([]);

        expect(messages.first, 'Exception: locked');
        expect(messages[1], contains('remotes of 1 repo(s)'));
        expect(messages.last, contains('ocean is up to date'));
      });
    });

    // .........................................................................
    group('local work in the ocean', () {
      /// A real checkout of a bare remote at `<ocean>/ggsuite/<name>`.
      Future<Directory> realRepo(String name) async {
        final remote = Directory(path.join(tempDir.path, 'remotes', name))
          ..createSync(recursive: true);
        await git(remote, ['init', '--bare', '-b', 'main']);
        final dir = Directory(path.join(oceanPath, 'ggsuite', name));
        await git(tempDir, ['clone', remote.path, dir.path]);
        // Commit and stash need an identity, also where git has none.
        await git(dir, ['config', 'user.name', 'gg']);
        await git(dir, ['config', 'user.email', 'gg@example.com']);
        File(path.join(dir.path, 'README.md')).writeAsStringSync('a');
        await git(dir, ['add', '.']);
        await git(dir, ['commit', '-m', 'Initial']);
        await git(dir, ['push', '-u', 'origin', 'main']);
        return dir;
      }

      setUp(() {
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenAnswer((_) async => <Repository>[]);
      });

      test('is stashed and a feature branch is left for main', () async {
        final dirty = await realRepo('gg_dirty');
        File(path.join(dirty.path, 'README.md')).writeAsStringSync('b');
        final feature = await realRepo('gg_feature');
        await git(feature, ['checkout', '-b', 'feature']);

        await run([]);

        expect(await git(dirty, ['status', '--porcelain']), isEmpty);
        expect(await git(dirty, ['stash', 'list']), isNotEmpty);
        expect(
          await git(feature, ['rev-parse', '--abbrev-ref', 'HEAD']),
          'main',
        );
        expect(
          messages,
          containsAll([
            'Stashed the local changes of ggsuite/gg_dirty',
            'Switched ggsuite/gg_feature from feature to main',
          ]),
        );
      });

      test('is only reported on a dry run', () async {
        final dirty = await realRepo('gg_dirty');
        File(path.join(dirty.path, 'README.md')).writeAsStringSync('b');

        await run(['--dry-run']);

        expect(await git(dirty, ['status', '--porcelain']), isNotEmpty);
        expect(await git(dirty, ['stash', 'list']), isEmpty);
        expect(
          messages,
          contains('Would stash the local changes of ggsuite/gg_dirty'),
        );
      });
    });

    // .........................................................................
    group('--dry-run', () {
      test('reports without changing anything', () async {
        final gone = createRepo(
          'ggsuite',
          'gg_gone',
          'git@github.com:ggsuite/gg_gone.git',
        );
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_new')]);

        await run(['--dry-run']);

        expect(gone.existsSync(), isTrue);
        verifyNever(() => gitCloner.cloneRepo(any(), any()));
        expect(messages, contains('✓ Would add ggsuite/gg_new'));
        expect(messages, contains('✓ Would move ggsuite/gg_gone to the trash'));
        expect(
          messages.last,
          contains(
            'Would update the ocean: 1 added, '
            '1 moved to the trash',
          ),
        );
      });
    });

    // .........................................................................
    group('failing organizations', () {
      test('are reported and their repos are kept', () async {
        final kept = createRepo(
          'ggsuite',
          'gg_one',
          'git@github.com:ggsuite/gg_one.git',
        );
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenThrow(Exception('gh not authenticated'));

        await run([]);

        expect(kept.existsSync(), isTrue);
        expect(messages, contains('Skipped ggsuite: gh not authenticated'));
      });

      test('with an unsupported platform are skipped', () async {
        writeOrganizations(
          '[{"id":"1","name":"gl","url":"https://gitlab.com/gl/"}]',
        );

        await run([]);

        expect(messages.first, contains('Skipped gl: unsupported platform'));
        verifyNever(() => gitHub.fetchOrgRepos(any()));
      });

      test('do not produce a summary when none answered', () async {
        when(() => gitHub.fetchOrgRepos('ggsuite'))
            .thenThrow(Exception('boom'));

        await run([]);

        expect(messages, hasLength(1));
      });
    });

    // .........................................................................
    test('without registered organizations it prints a hint', () async {
      writeOrganizations('[]');

      await run([]);

      expect(
        messages.single,
        contains('No organizations registered. Run gg do add <org-url> first.'),
      );
    });

    // .........................................................................
    test('migrates a flat workspace before comparing', () async {
      // A repo lying flat in the ocean, as gg created it before
      // the organization folders existed.
      final flat = Directory(path.join(oceanPath, 'gg_one'))
        ..createSync(recursive: true);
      Directory(path.join(flat.path, '.git')).createSync();
      File(path.join(flat.path, '.git', 'config')).writeAsStringSync(
        '[remote "origin"]\n\turl = git@github.com:ggsuite/gg_one.git\n',
      );
      when(() => gitHub.fetchOrgRepos('ggsuite'))
          .thenAnswer((_) async => [ghRepo('ggsuite', 'gg_one')]);

      await run([]);

      expect(
        Directory(path.join(oceanPath, 'ggsuite', 'gg_one')).existsSync(),
        isTrue,
      );
      verifyNever(() => gitCloner.cloneRepo(any(), any()));
    });
  });
}
