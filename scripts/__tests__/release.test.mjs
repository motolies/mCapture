import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import * as fs from 'node:fs';
import path from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { gunzipSync } from 'node:zlib';
import {
  checkIdentity,
  checkTag,
  checkVersions,
  githubRepository,
  main,
  validateVersion,
  versionUpdates,
} from '../release.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const INFO_PLIST = 'Resources/Info.plist';
const GUIDE = '설치-안내.md';
const fixtureBase = path.join(ROOT, 'build/tmp/release-tests');
fs.mkdirSync(fixtureBase, { recursive: true });
const fixtures = [];
const CERTIFICATE = Buffer.from('public test signing certificate');
const PIN = {
  schemaVersion: 1,
  commonName: 'motolies',
  sha1: 'A'.repeat(40),
  sha256: createHash('sha256').update(CERTIFICATE).digest('hex').toUpperCase(),
  notAfter: '2035-01-01T00:00:00Z',
};
const DMG = 'mCapture-1.2.3.dmg';
const ARCHIVE = 'mCapture.app.tar.gz';
const ASSETS = [DMG, ARCHIVE, 'latest.json', 'manifest.json', 'SHA256SUMS'].sort();
after(() => {
  for (const root of fixtures) fs.rmSync(root, { recursive: true, force: true });
  // 동시에 도는 다른 테스트의 폴더는 남기고 빈 폴더만 지운다
  for (const directory of [fixtureBase, path.dirname(fixtureBase)])
    try {
      fs.rmdirSync(directory);
    } catch (error) {
      if (!['ENOTEMPTY', 'ENOENT'].includes(error.code)) throw error;
    }
});

/** 실제 저장소와 분리된 fixture에서만 Git 이력을 만든다. */
function git(root, ...args) {
  const result = spawnSync(
    'git',
    [
      '-c',
      'user.name=Release Test',
      '-c',
      'user.email=test@example.invalid',
      '-c',
      'commit.gpgSign=false',
      '-c',
      'tag.gpgSign=false',
      ...args,
    ],
    { cwd: root, encoding: 'utf8' },
  );
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
}

/** 파일의 SHA-256 (manifest.json·SHA256SUMS 와 같은 소문자 표기) */
function hash(file) {
  return createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

/** 릴리스가 읽는 실제 파일을 복사하고 버전을 1.2.3 으로 맞춘 별도 Git 저장소를 만든다. */
function fixture() {
  const root = fs.mkdtempSync(path.join(fixtureBase, 'case-'));
  fixtures.push(root);
  for (const file of [INFO_PLIST, 'Resources/AppIcon.icns', `docs/${GUIDE}`, '.gitignore']) {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
    fs.copyFileSync(path.join(ROOT, file), path.join(root, file));
  }
  for (const [file, text] of versionUpdates(root, '1.2.3'))
    fs.writeFileSync(path.join(root, file), text);
  fs.mkdirSync(path.join(root, 'packaging'));
  fs.writeFileSync(path.join(root, 'packaging/signing-identity.json'), JSON.stringify(PIN));
  git(root, 'init', '-q');
  git(root, 'add', '.');
  git(root, 'commit', '-qm', 'fixture');
  return root;
}

/** 가짜 GitHub 저장소의 상태. fail 에 적은 단계는 원격에 반영된 뒤(upload 는 일부만) 한 번 실패한다. */
function fakeRemote(master, state = {}) {
  return { url: 'https://github.com/owner/repo.git', master, fail: undefined, ...state };
}

/** 원격을 읽고 바꾸는 git·gh·curl 호출을 가짜 저장소 상태로 처리한다. */
function remoteCommand(root, remote, program, args) {
  const tag = '1.2.3';
  const failAfter = (step) => {
    if (remote.fail !== step) return;
    remote.fail = undefined;
    throw new Error(`${step} failed`);
  };
  if (program === 'curl') {
    assert.equal(args[0], '-fsSL');
    const [, name] =
      /^https:\/\/github\.com\/owner\/repo\/releases\/latest\/download\/([\w.]+)$/.exec(args[1]);
    failAfter('curl');
    assert.equal(remote.release.isDraft, false);
    return remote.latest?.[name] ?? remote.release.bodies[name];
  }
  if (program === 'git') {
    if (args[0] === 'remote') return remote.url;
    if (args[0] === 'ls-remote') {
      assert.deepEqual(args, ['ls-remote', 'origin', 'refs/heads/master', `refs/tags/${tag}`]);
      return [
        remote.master && `${remote.master}\trefs/heads/master`,
        remote.tag && `${remote.tag}\trefs/tags/${tag}`,
      ]
        .filter(Boolean)
        .join('\n');
    }
    assert.deepEqual(args, [
      'push',
      '--atomic',
      'origin',
      'refs/heads/master:refs/heads/master',
      `refs/tags/${tag}`,
    ]);
    remote.master = git(root, 'rev-parse', 'refs/heads/master');
    remote.tag = git(root, 'rev-parse', `refs/tags/${tag}`);
    failAfter('push');
    return '';
  }
  if (args[0] === 'auth') {
    failAfter('auth');
    return '';
  }
  assert.equal(args[0], 'release');
  assert.equal(args[2], tag);
  assert.equal(args[args.indexOf('--repo') + 1], 'owner/repo');
  if (args[1] === 'view') {
    failAfter('view');
    if (!remote.release) throw new Error('gh failed (1): release not found');
    const { isDraft, assets } = remote.release;
    return JSON.stringify({
      isDraft,
      tagName: tag,
      assets,
      publishedAt: isDraft ? null : '2026-01-02T03:04:05Z',
      url: `https://github.com/owner/repo/releases/tag/${isDraft ? 'untagged-1' : tag}`,
    });
  }
  if (args[1] === 'create') {
    assert.equal(remote.release, undefined);
    assert.ok(remote.tag, '--verify-tag needs the remote tag');
    assert.ok(args.includes('--draft') && args.includes('--verify-tag'));
    remote.release = {
      isDraft: true,
      title: args[args.indexOf('--title') + 1],
      notes: fs.readFileSync(args[args.indexOf('--notes-file') + 1], 'utf8'),
      assets: [],
      bodies: {},
    };
    failAfter('create');
    return '';
  }
  if (args[1] === 'upload') {
    assert.equal(remote.release.isDraft, true);
    assert.ok(args.includes('--clobber'));
    for (const file of args.slice(3, args.indexOf('--repo'))) {
      const body = fs.readFileSync(path.join(root, file));
      const name = path.basename(file);
      remote.release.bodies[name] = body.toString();
      remote.release.assets = remote.release.assets.filter((asset) => asset.name !== name);
      remote.release.assets.push({
        name,
        size: body.length,
        state: 'uploaded',
        digest: `sha256:${remote.corrupt === name ? '0'.repeat(64) : createHash('sha256').update(body).digest('hex')}`,
      });
      failAfter('upload');
    }
    return '';
  }
  assert.deepEqual(args.slice(1), [
    'edit',
    tag,
    '--repo',
    'owner/repo',
    '--draft=false',
    '--latest',
  ]);
  remote.release.isDraft = false;
  failAfter('edit');
  return '';
}

/** 실제 tar 를 돌린다. 묶을 때 change 가 있으면 앱의 사본을 고쳐 어긋난 묶음을 만든다. */
function tar(root, args, change) {
  const run = (list) => {
    const result = spawnSync('/usr/bin/tar', list, { encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
  };
  const from = args.indexOf('-C') + 1;
  if (!change || !args.includes('-czf')) return run(args);
  const source = fs.mkdtempSync(path.join(root, 'build/archive-'));
  const app = args[from + 1];
  fs.cpSync(path.join(args[from], app), path.join(source, app), {
    recursive: true,
    verbatimSymlinks: true,
  });
  change(source);
  run([...args.slice(0, from), source, ...fs.readdirSync(source)]);
}

/** 앱 빌드만 고른다. */
const isBuild = (call) => call.program.endsWith('/scripts/make-dmg.sh');

/** make-dmg.sh 대신 build/ 에 앱과 DMG 를 만든다. overrides 의 훅으로 어긋난 결과를 만든다. */
function fakeBuild(root, overrides) {
  const app = path.join(root, 'build/mCapture.app');
  const dmg = path.join(root, `build/mCapture-${checkVersions(root)}.dmg`);
  // 옛 결과가 남아 있으면 빌드가 조용히 실패했을 때 그것을 배포하게 된다
  assert.equal(fs.existsSync(app), false);
  assert.equal(fs.existsSync(dmg), false);
  fs.mkdirSync(path.join(app, 'Contents/MacOS'), { recursive: true });
  fs.mkdirSync(path.join(app, 'Contents/Resources'));
  fs.writeFileSync(path.join(app, 'Contents/Info.plist'), 'fixture plist');
  fs.writeFileSync(path.join(app, 'Contents/MacOS/mCapture'), 'fixture arm64 binary');
  fs.copyFileSync(
    path.join(root, 'Resources/AppIcon.icns'),
    path.join(app, 'Contents/Resources/AppIcon.icns'),
  );
  fs.symlinkSync('Resources/AppIcon.icns', path.join(app, 'Contents/icon'));
  overrides.bundle?.(app);
  fs.writeFileSync(dmg, 'fixture dmg');
}

/** OS 도구만 대체하고 Git은 fixture에서 실제로 실행한다. 원격 명령은 가짜 저장소를 준 경우에만 받는다. */
function runner(root, overrides = {}) {
  const calls = [];
  const run = (program, args, options = {}) => {
    calls.push({ program, args, options });
    if (
      overrides.remote &&
      (['gh', 'curl'].includes(program) ||
        (program === 'git' && ['ls-remote', 'push', 'remote'].includes(args[0])))
    )
      return remoteCommand(root, overrides.remote, program, args);
    if (program === 'git') return git(root, ...args);
    if (program === 'swift')
      return JSON.stringify({
        ...PIN,
        status: 'ready',
        keychain: '/test/login.keychain-db',
        ...overrides.identity,
      });
    if (program === path.join(root, 'scripts/make-dmg.sh')) {
      assert.deepEqual(args, []);
      // 업데이터는 켜고, 변형은 make-dmg.sh 가 정하도록 부른 셸의 값을 넘기지 않는다
      assert.deepEqual(options, {
        cwd: root,
        stdio: 'inherit',
        env: { PATH: '/test/bin', MCAPTURE_BUILD_UPDATER: '1' },
      });
      fakeBuild(root, overrides);
      return '';
    }
    if (program === '/usr/bin/tar') {
      tar(root, args, overrides.archive);
      return '';
    }
    if (program === '/usr/bin/plutil') {
      const value = {
        CFBundleShortVersionString: checkVersions(root),
        CFBundleIdentifier: 'com.motolies.mcapture',
        LSMinimumSystemVersion: '15.0',
        CFBundleExecutable: 'mCapture',
        MCaptureGitCommit: git(root, 'rev-parse', '--short=7', 'HEAD'),
        MCaptureUpdater: 'true',
        ...overrides.plist,
      }[args[1]];
      // 실제 plutil 처럼 없는 키는 실패로 답한다
      if (value === undefined) throw new Error(`plutil failed (1): no value at ${args[1]}`);
      return value;
    }
    if (program === '/usr/bin/lipo') return overrides.arch ?? 'arm64';
    if (program === '/usr/bin/codesign') {
      if (overrides.signatureFailure && args[0] === '--verify')
        throw new Error('invalid signature');
      if (args[0] === '--display') {
        assert.match(args[1], /^--extract-certificates=/);
        fs.writeFileSync(
          `${args[1].slice('--extract-certificates='.length)}0`,
          overrides.certificate ?? CERTIFICATE,
        );
      }
      return '';
    }
    if (program === '/usr/bin/hdiutil') {
      if (args[0] === 'verify' && overrides.dmgFailure) throw new Error('invalid image');
      if (args[0] === 'attach') {
        assert.ok(args.includes('-readonly'));
        const mount = args[args.indexOf('-mountpoint') + 1];
        fs.cpSync(path.join(root, 'build/mCapture.app'), path.join(mount, 'mCapture.app'), {
          recursive: true,
          verbatimSymlinks: true,
        });
        fs.symlinkSync(overrides.applications ?? '/Applications', path.join(mount, 'Applications'));
        fs.copyFileSync(path.join(root, 'docs', GUIDE), path.join(mount, GUIDE));
        overrides.dmg?.(mount);
      }
      if (args[0] === 'detach')
        for (const name of fs.readdirSync(args[1]))
          fs.rmSync(path.join(args[1], name), { recursive: true });
      return '';
    }
    throw new Error(`Unexpected command: ${program}`);
  };
  return { run, calls };
}

/** 릴리스 명령의 테스트 환경을 만든다. */
function context(root, overrides = {}) {
  return {
    ...runner(root, overrides),
    root,
    platform: 'darwin',
    arch: 'arm64',
    env: { PATH: '/test/bin', MCAPTURE_VARIANT: 'dev' },
    now: new Date('2026-01-01'),
  };
}

test('strict stable versions reject suffixes and leading zeroes', () => {
  assert.equal(validateVersion('0.1.0'), '0.1.0');
  for (const version of [
    'v1.0.0',
    '01.0.0',
    '1.2',
    '1.2.3-rc.1',
    '1.2.3+build',
    '../1.2.3',
    undefined,
  ])
    assert.throws(() => validateVersion(version));
});

test('prepare changes only the version in Info.plist', () => {
  const root = fixture();
  const file = path.join(root, INFO_PLIST);
  const before = fs.readFileSync(file, 'utf8');
  assert.deepEqual(main(['prepare', '2.3.4'], context(root)).files, [INFO_PLIST]);
  assert.equal(checkVersions(root), '2.3.4');
  const [head, tail, ...rest] = before.split('<string>1.2.3</string>');
  assert.deepEqual(rest, []);
  assert.equal(fs.readFileSync(file, 'utf8'), `${head}<string>2.3.4</string>${tail}`);
  assert.equal(git(root, 'status', '--porcelain'), `M ${INFO_PLIST}`);
});

test('the same version preserves the real Info.plist', () => {
  for (const [file, content] of versionUpdates(ROOT, checkVersions(ROOT)))
    assert.equal(content, fs.readFileSync(path.join(ROOT, file), 'utf8'));
});

test('prepare dry-run never writes and actual prepare rejects dirty workspaces', () => {
  const root = fixture();
  const file = path.join(root, INFO_PLIST);
  const before = fs.readFileSync(file, 'utf8');
  fs.writeFileSync(path.join(root, 'untracked'), 'keep');
  assert.equal(main(['prepare', '2.0.0', '--dry-run'], context(root)).dryRun, true);
  assert.throws(() => main(['prepare', '2.0.0'], context(root)), /clean working tree/);
  assert.equal(fs.readFileSync(file, 'utf8'), before);
});

test('missing, duplicate, and malformed plist versions are rejected', () => {
  const root = fixture();
  const file = path.join(root, INFO_PLIST);
  const text = fs.readFileSync(file, 'utf8');
  const [field] = /<key>CFBundleShortVersionString<\/key>\s*<string>1\.2\.3<\/string>/.exec(text);
  for (const [changed, expected] of [
    [text.replace(field, ''), /Expected one/],
    [text.replace(field, `${field}${field}`), /Expected one/],
    [text.replace(field, field.replace(/string>/g, 'integer>')), /Expected one/],
    [text.replace(field, field.replace('1.2.3', '1.2')), /X\.Y\.Z/],
  ]) {
    fs.writeFileSync(file, changed);
    assert.throws(() => checkVersions(root), expected);
    assert.throws(() => versionUpdates(root, '2.0.0'), expected);
  }
});

test('unknown commands and extra arguments are rejected', () => {
  const root = fixture();
  for (const args of [[], ['all'], ['tag', '1.2.3'], ['prepare', '1.2.3', 'extra'], ['prepare']])
    assert.throws(() => main(args, context(root)), /Usage|X\.Y\.Z/);
});

test('tag creates one annotated local tag and never pushes', () => {
  const root = fixture();
  const ctx = context(root);
  assert.equal(main(['tag', '--dry-run'], ctx).tag, '1.2.3');
  assert.equal(git(root, 'tag'), '');
  main(['tag'], ctx);
  assert.equal(checkTag(ctx.run, root, '1.2.3'), '1.2.3');
  assert.equal(git(root, 'cat-file', '-t', '1.2.3'), 'tag');
  assert.equal(
    ctx.calls.some((call) => call.args.includes('push')),
    false,
  );
  assert.throws(() => main(['tag'], ctx), /already exists/);
});

test('check rejects missing, lightweight, multiple, and ancestor-only release tags', () => {
  const root = fixture();
  const { run } = runner(root);
  assert.throws(() => checkTag(run, root, '1.2.3'), /exactly one/);
  git(root, 'tag', '1.2.3');
  assert.throws(() => checkTag(run, root, '1.2.3'), /annotated/);
  git(root, 'tag', '-d', '1.2.3');
  git(root, 'tag', '-a', '1.2.3', '-m', 'release');
  git(root, 'tag', '-a', '1.2.4', '-m', 'other');
  assert.throws(() => checkTag(run, root, '1.2.3'), /exactly one/);
  git(root, 'tag', '-d', '1.2.4');
  git(root, 'commit', '--allow-empty', '-qm', 'after tag');
  assert.throws(() => checkTag(run, root, '1.2.3'), /exactly one/);
});

test('old lightweight tags matter only when they point at HEAD', () => {
  const root = fixture();
  git(root, 'tag', '1.2.2');
  assert.throws(() => main(['tag'], context(root)), /HEAD already has a release tag/);
  git(root, 'commit', '--allow-empty', '-qm', 'next');
  const ctx = context(root);
  main(['tag'], ctx);
  assert.equal(
    git(root, 'for-each-ref', '--format=%(contents)', 'refs/tags/1.2.3'),
    'mCapture 1.2.3',
  );
  assert.equal(main(['check'], ctx).tag, '1.2.3');
});

test('check rejects a dirty tree and hosts other than Apple Silicon macOS', () => {
  const root = fixture();
  main(['tag'], context(root));
  for (const host of [{ platform: 'linux' }, { arch: 'x64' }])
    assert.throws(() => main(['check'], { ...context(root), ...host }), /Apple Silicon/);
  fs.writeFileSync(path.join(root, 'untracked'), 'keep');
  assert.throws(() => main(['check'], context(root)), /clean working tree/);
});

test('identity pin requires matching ready identity and valid expiration', () => {
  const root = fixture();
  assert.equal(checkIdentity(runner(root).run, root).sha256, PIN.sha256);
  assert.throws(
    () => checkIdentity(runner(root, { identity: { status: 'missing' } }).run, root),
    /identity/,
  );
  assert.throws(
    () => checkIdentity(runner(root, { identity: { sha1: 'B'.repeat(40) } }).run, root),
    /identity/,
  );
  assert.throws(() => checkIdentity(runner(root).run, root, new Date('2040-01-01')), /expired/);
});

test('identity pin with a name other than the shared certificate is rejected', () => {
  const root = fixture();
  fs.writeFileSync(
    path.join(root, 'packaging/signing-identity.json'),
    JSON.stringify({ ...PIN, commonName: 'mCapture' }),
  );
  assert.throws(
    () => checkIdentity(runner(root, { identity: { commonName: 'mCapture' } }).run, root),
    /Invalid signing identity pin/,
  );
});

test('macos dry-run validates without building, tagging, or publishing', () => {
  const root = fixture();
  const ctx = context(root);
  main(['tag'], ctx);
  assert.equal(main(['macos', '--dry-run'], ctx).output, 'release/1.2.3');
  assert.equal(ctx.calls.some(isBuild), false);
  assert.equal(fs.existsSync(path.join(root, 'release')), false);
});

test('successful packaging writes the verified folder and refuses overwrite', () => {
  const root = fixture();
  // 이전 빌드가 남긴 결과는 빌드 전에 지운다 (fakeBuild 가 확인한다)
  fs.mkdirSync(path.join(root, 'build/mCapture.app'), { recursive: true });
  fs.writeFileSync(path.join(root, 'build', DMG), 'stale');
  const ctx = context(root);
  main(['tag'], ctx);
  assert.equal(main(['macos'], ctx).output, 'release/1.2.3');
  const output = path.join(root, 'release/1.2.3');
  const executable = 'mCapture.app/Contents/MacOS/mCapture';
  assert.deepEqual(fs.readdirSync(output).sort(), [...ASSETS, 'mCapture.app'].sort());
  assert.equal(
    fs.readlinkSync(path.join(output, 'mCapture.app/Contents/icon')),
    'Resources/AppIcon.icns',
  );
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(output, 'manifest.json'), 'utf8')), {
    schemaVersion: 1,
    product: 'mCapture',
    version: '1.2.3',
    tag: '1.2.3',
    commit: git(root, 'rev-parse', 'HEAD'),
    target: 'aarch64-apple-darwin',
    bundleIdentifier: 'com.motolies.mcapture',
    minimumSystemVersion: '15.0',
    signing: PIN,
    notarized: false,
    executableSha256: hash(path.join(output, executable)),
    dmgSha256: hash(path.join(output, DMG)),
    updater: { archive: ARCHIVE, archiveSha256: hash(path.join(output, ARCHIVE)) },
  });
  assert.equal(
    fs.readFileSync(path.join(output, 'SHA256SUMS'), 'utf8'),
    [DMG, ARCHIVE, 'latest.json', 'manifest.json', executable]
      .map((name) => `${hash(path.join(output, name))}  ${name}\n`)
      .join(''),
  );
  // 앱 사본과 DMG·업데이트 묶음 안의 앱을 모두 검증한다
  assert.equal(
    ctx.calls.filter((call) => call.program === '/usr/bin/codesign' && call.args[0] === '--verify')
      .length,
    3,
  );
  assert.throws(() => main(['macos'], ctx), /already exists/);
  assert.equal(ctx.calls.filter(isBuild).length, 1);
  assert.equal(fs.existsSync(path.join(root, 'release/.release.lock')), false);
  assert.deepEqual(fs.readdirSync(path.join(root, 'build/tmp')), []);
});

test('packaging describes the update archive for installed apps', () => {
  const root = fixture();
  git(root, 'tag', '-a', '1.2.2', '-m', 'previous');
  git(root, 'commit', '--allow-empty', '-qm', '첫 기능');
  git(root, 'commit', '--allow-empty', '-qm', '둘째 기능');
  const ctx = context(root);
  main(['tag'], ctx);
  main(['macos'], ctx);
  const output = path.join(root, 'release/1.2.3');
  const archive = path.join(output, ARCHIVE);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(output, 'latest.json'), 'utf8')), {
    schemaVersion: 1,
    version: '1.2.3',
    notes: '- 둘째 기능\n- 첫 기능',
    pub_date: '2026-01-01T00:00:00.000Z',
    platforms: {
      'darwin-aarch64': {
        url: `https://github.com/motolies/mCapture/releases/download/1.2.3/${ARCHIVE}`,
        sha256: hash(archive),
        size: fs.statSync(archive).size,
      },
    },
  });
});

test('the update archive keeps links and modes and leaves out macOS side files', () => {
  const root = fixture();
  const ctx = context(root, {
    bundle: (app) => {
      fs.chmodSync(path.join(app, 'Contents/MacOS/mCapture'), 0o755);
      const icon = path.join(app, 'Contents/Resources/AppIcon.icns');
      const args = ['-w', 'com.example.note', 'x', icon];
      assert.equal(spawnSync('/usr/bin/xattr', args).status, 0);
    },
  });
  main(['tag'], ctx);
  main(['macos'], ctx);
  const archive = path.join(root, 'release/1.2.3', ARCHIVE);
  // tar 는 `._` 항목을 풀면서 합쳐 버리므로 압축을 푼 바이트에서 찾는다
  const bytes = gunzipSync(fs.readFileSync(archive));
  assert.equal(bytes.includes('/._'), false);
  assert.equal(bytes.includes('com.example.note'), false);
  const directory = path.join(root, 'build/unpacked');
  fs.mkdirSync(directory);
  tar(root, ['-xzf', archive, '-C', directory]);
  assert.deepEqual(fs.readdirSync(directory), ['mCapture.app']);
  const contents = path.join(directory, 'mCapture.app/Contents');
  assert.equal(fs.readlinkSync(path.join(contents, 'icon')), 'Resources/AppIcon.icns');
  assert.equal(fs.statSync(path.join(contents, 'MacOS/mCapture')).mode & 0o111, 0o111);
});

/** 이미 끝난 프로세스의 PID (자식 프로세스를 돌려 끝낸 뒤의 번호) */
function deadPid() {
  const child = spawnSync(process.execPath, ['-e', '']);
  assert.equal(child.status, 0);
  return child.pid;
}

/** release 폴더에 잠금 파일과 남은 staging 폴더를 만든다 */
function leftover(root, lockText, stagings) {
  const releases = path.join(root, 'release');
  fs.mkdirSync(releases, { recursive: true });
  for (const name of stagings) {
    fs.mkdirSync(path.join(releases, name), { recursive: true });
    fs.writeFileSync(path.join(releases, name, 'partial'), 'partial');
  }
  fs.writeFileSync(path.join(releases, '.release.lock'), lockText);
  return path.join(releases, '.release.lock');
}

test('packaging takes over a lock left by a dead process and removes its staging folders', () => {
  const root = fixture();
  const lock = leftover(root, `${deadPid()}\n`, ['.staging-1.2.3-old', '.staging-1.2.0-old']);
  // 빌드하는 동안 잠금에는 이 프로세스의 PID 가 적혀 있다
  let held;
  const ctx = context(root, { bundle: () => (held = fs.readFileSync(lock, 'utf8')) });
  main(['tag'], ctx);
  assert.equal(main(['macos'], ctx).output, 'release/1.2.3');
  assert.equal(held, `${process.pid}\n`);
  assert.deepEqual(fs.readdirSync(path.join(root, 'release')), ['1.2.3']);
});

test('packaging refuses a lock held by a live process and names its PID and path', () => {
  const root = fixture();
  const lock = leftover(root, `${process.pid}\n`, ['.staging-1.2.3-live']);
  const ctx = context(root);
  main(['tag'], ctx);
  assert.throws(
    () => main(['macos'], ctx),
    (error) => error.message.includes(`PID ${process.pid}`) && error.message.includes(lock),
  );
  assert.equal(fs.readFileSync(lock, 'utf8'), `${process.pid}\n`);
  assert.equal(fs.existsSync(path.join(root, 'release/.staging-1.2.3-live/partial')), true);
  assert.equal(ctx.calls.some(isBuild), false);
});

test('packaging refuses a lock without an owner PID instead of guessing', () => {
  const root = fixture();
  const lock = leftover(root, '', []);
  const ctx = context(root);
  main(['tag'], ctx);
  assert.throws(
    () => main(['macos'], ctx),
    (error) => /no owner PID/.test(error.message) && error.message.includes(lock),
  );
  assert.equal(fs.existsSync(lock), true);
});

/** 앱 번들 안의 파일을 바꾸는 빌드 훅 */
const inApp = (file, text) => (app) => fs.writeFileSync(path.join(app, 'Contents', file), text);
/** 붙인 DMG 나 묶기 직전 폴더 안의 파일을 바꾸는 훅 */
const inFolder = (file, text) => (folder) => fs.writeFileSync(path.join(folder, file), text);
for (const [name, overrides, expected] of [
  ['bad signature', { signatureFailure: true }, /invalid signature/],
  ['wrong certificate', { certificate: Buffer.from('other cert') }, /certificate/],
  [
    'wrong app version',
    { plist: { CFBundleShortVersionString: '9.9.9' } },
    /CFBundleShortVersionString/,
  ],
  [
    'development bundle identifier',
    { plist: { CFBundleIdentifier: 'com.motolies.mcapture.dev' } },
    /bundle identifier/,
  ],
  ['wrong minimum system', { plist: { LSMinimumSystemVersion: '14.0' } }, /minimum macOS/],
  ['wrong executable name', { plist: { CFBundleExecutable: 'mCaptureDev' } }, /bundle executable/],
  ['another build commit', { plist: { MCaptureGitCommit: '0000000' } }, /MCaptureGitCommit/],
  ['missing build commit', { plist: { MCaptureGitCommit: '' } }, /MCaptureGitCommit/],
  [
    'missing official build mark',
    { plist: { MCaptureUpdater: undefined } },
    /not built as an official release/,
  ],
  [
    'disabled official build mark',
    { plist: { MCaptureUpdater: 'false' } },
    /not built as an official release/,
  ],
  ['wrong architecture', { arch: 'x86_64 arm64' }, /arm64/],
  ['wrong app icon', { bundle: inApp('Resources/AppIcon.icns', 'old') }, /AppIcon\.icns/],
  ['damaged DMG', { dmgFailure: true }, /invalid image/],
  [
    'wrong DMG app',
    { dmg: inFolder('mCapture.app/Contents/MacOS/mCapture', 'wrong binary') },
    /different application/,
  ],
  ['wrong Applications link', { applications: '/Other' }, /Applications link/],
  ['wrong install guide', { dmg: inFolder(GUIDE, 'old') }, /설치-안내\.md is missing or differs/],
  [
    'missing install guide',
    { dmg: (mount) => fs.unlinkSync(path.join(mount, GUIDE)) },
    /설치-안내\.md is missing or differs/,
  ],
  [
    'wrong app in the update archive',
    { archive: inFolder('mCapture.app/Contents/MacOS/mCapture', 'wrong binary') },
    /archive contains a different application/,
  ],
  [
    'incomplete app in the update archive',
    {
      archive: (directory) =>
        fs.unlinkSync(path.join(directory, 'mCapture.app/Contents/Resources/AppIcon.icns')),
    },
    /AppIcon\.icns is missing or differs/,
  ],
  [
    'extra file in the update archive',
    { archive: inFolder('extra', 'x') },
    /contain only mCapture\.app/,
  ],
])
  test(`packaging does not create a release after ${name}`, () => {
    const root = fixture();
    const ctx = context(root, overrides);
    main(['tag'], ctx);
    assert.throws(() => main(['macos'], ctx), expected);
    assert.deepEqual(fs.readdirSync(path.join(root, 'release')), []);
    const count = (action) =>
      ctx.calls.filter((call) => call.program === '/usr/bin/hdiutil' && call.args[0] === action)
        .length;
    assert.equal(
      count('attach'),
      overrides.dmg || overrides.applications || overrides.archive ? 1 : 0,
    );
    assert.equal(count('detach'), count('attach'));
  });

test('packaging refuses an app built from uncommitted changes', () => {
  const root = fixture();
  const built = `${git(root, 'rev-parse', '--short=7', 'HEAD')}-dirty`;
  const ctx = context(root, { plist: { MCaptureGitCommit: built } });
  main(['tag'], ctx);
  assert.throws(() => main(['macos'], ctx), /MCaptureGitCommit \(.*-dirty\) does not match HEAD/);
  assert.deepEqual(fs.readdirSync(path.join(root, 'release')), []);
});

test('packaging refuses sources that change during the build', () => {
  for (const [change, expected] of [
    [(root) => fs.writeFileSync(path.join(root, 'late'), 'x'), /clean working tree/],
    [(root) => git(root, 'commit', '--allow-empty', '-qm', 'late'), /Source changed/],
    [(root) => git(root, 'tag', '-a', '1.2.4', '-m', 'late'), /exactly one/],
  ]) {
    const root = fixture();
    const commit = git(root, 'rev-parse', '--short=7', 'HEAD');
    const ctx = context(root, {
      plist: { MCaptureGitCommit: commit },
      bundle: () => change(root),
    });
    main(['tag'], ctx);
    assert.throws(() => main(['macos'], ctx), expected);
    assert.deepEqual(fs.readdirSync(path.join(root, 'release')), []);
  }
});

/** 직전 릴리스가 올라간 원격과, 그 뒤 커밋 두 개를 태그·패키징까지 마친 로컬을 만든다. */
function publishable() {
  const root = fixture();
  git(root, 'branch', '-M', 'master');
  git(root, 'tag', '-a', '1.2.2', '-m', 'previous');
  const remote = fakeRemote(git(root, 'rev-parse', 'HEAD'));
  git(root, 'commit', '--allow-empty', '-qm', '첫 기능');
  git(root, 'commit', '--allow-empty', '-qm', '둘째 기능');
  main(['tag'], context(root));
  main(['macos'], context(root));
  return { root, remote, folder: path.join(root, 'release/1.2.3') };
}

/** 업데이터가 없던 때의 릴리스 폴더처럼 묶음과 latest.json 을 폴더와 SHA256SUMS 에서 뺀다. */
function removeUpdateFiles(folder) {
  const sums = path.join(folder, 'SHA256SUMS');
  const names = [ARCHIVE, 'latest.json'];
  for (const name of names) fs.unlinkSync(path.join(folder, name));
  const lines = fs.readFileSync(sums, 'utf8').split('\n');
  fs.writeFileSync(
    sums,
    lines.filter((line) => !names.some((name) => line.endsWith(`  ${name}`))).join('\n'),
  );
}

/** 게시를 한 번 실행해 결과(또는 오류)와 원격 쓰기·받는 쪽 확인의 순서를 돌려준다. 서명 키·플랫폼은 없다. */
function publish(root, remote, ...flags) {
  const ctx = context(root, { remote, identity: { status: 'missing' } });
  ctx.platform = 'linux';
  let result;
  let error;
  try {
    result = main(['publish', ...flags], ctx);
  } catch (caught) {
    error = caught;
  }
  const steps = ctx.calls.flatMap(({ program, args }) => {
    if (program === 'curl') return ['curl'];
    if (program === 'git' && args[0] === 'push') return ['push'];
    if (program === 'gh' && ['create', 'upload', 'edit'].includes(args[1])) return [args[1]];
    return [];
  });
  return { result, error, steps };
}

test('publish pushes, drafts, uploads, publishes, verifies and then records', () => {
  const { root, remote, folder } = publishable();
  fs.writeFileSync(path.join(folder, '.DS_Store'), 'finder');
  const { result, error, steps } = publish(root, remote);
  assert.ifError(error);
  assert.deepEqual(steps, ['push', 'create', 'upload', 'edit', 'curl', 'curl']);
  assert.equal(remote.release.title, '둘째 기능');
  assert.equal(remote.release.notes, '- 둘째 기능\n- 첫 기능\n');
  assert.deepEqual(remote.release.assets.map((asset) => asset.name).sort(), ASSETS);
  assert.equal(result.action, 'publish');
  assert.deepEqual(result.upload, ASSETS);
  const url = 'https://github.com/owner/repo/releases/tag/1.2.3';
  assert.equal(result.url, url);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(folder, 'published.json'), 'utf8')), {
    schemaVersion: 1,
    tag: '1.2.3',
    commit: git(root, 'rev-parse', 'HEAD'),
    url,
    publishedAt: '2026-01-02T03:04:05Z',
    assets: ASSETS.map((name) => ({
      name,
      sha256: createHash('sha256')
        .update(fs.readFileSync(path.join(folder, name)))
        .digest('hex'),
    })),
  });
  assert.deepEqual(
    fs
      .readdirSync(path.join(root, 'build/tmp'))
      .filter((name) => name.startsWith('release-notes-')),
    [],
  );
});

test('publish without a previous release tag notes only the HEAD commit', () => {
  const { root, remote } = publishable();
  git(root, 'tag', '-d', '1.2.2');
  assert.ifError(publish(root, remote).error);
  assert.equal(remote.release.notes, '- 둘째 기능\n');
});

test('publish dry-run reports the remaining work without any write', () => {
  const { root, remote, folder } = publishable();
  const fresh = publish(root, remote, '--dry-run');
  assert.ifError(fresh.error);
  assert.deepEqual(fresh.steps, []);
  const { push, createDraft, upload, skip } = fresh.result;
  assert.deepEqual(
    { push, createDraft, upload, skip },
    { push: true, createDraft: true, upload: ASSETS, skip: [] },
  );
  // 일부만 올라간 뒤에는 남은 파일만 할 일로 보인다
  remote.fail = 'upload';
  assert.match(publish(root, remote).error.message, /upload failed/);
  const partial = publish(root, remote, '--dry-run');
  assert.deepEqual(partial.steps, []);
  assert.equal(partial.result.push, false);
  assert.equal(partial.result.createDraft, false);
  assert.deepEqual(partial.result.skip, ASSETS.slice(0, 1));
  assert.deepEqual(partial.result.upload, ASSETS.slice(1));
  assert.equal(fs.existsSync(path.join(folder, 'published.json')), false);
});

// 원격에는 반영됐지만 실패로 보고된 경우까지, 다음 실행은 원격 상태를 읽고 남은 일만 한다.
for (const [step, remaining] of [
  ['push', ['create', 'upload', 'edit', 'curl', 'curl']],
  ['create', ['upload', 'edit', 'curl', 'curl']],
  ['upload', ['upload', 'edit', 'curl', 'curl']],
  ['edit', ['curl', 'curl']],
  ['curl', ['curl', 'curl']],
])
  test(`publish resumes after a failure at ${step}`, () => {
    const { root, remote, folder } = publishable();
    remote.fail = step;
    const failed = publish(root, remote);
    assert.match(failed.error.message, new RegExp(`${step} failed`));
    assert.equal(failed.steps.at(-1), step);
    assert.equal(fs.existsSync(path.join(folder, 'published.json')), false);
    const resumed = publish(root, remote);
    assert.ifError(resumed.error);
    assert.deepEqual(resumed.steps, remaining);
    if (step === 'upload') assert.deepEqual(resumed.result.upload, ASSETS.slice(1));
    assert.equal(remote.release.isDraft, false);
    assert.equal(fs.existsSync(path.join(folder, 'published.json')), true);
  });

test('publish accepts an identical published release and refuses a different one', () => {
  const { root, remote, folder } = publishable();
  assert.ifError(publish(root, remote).error);
  const again = publish(root, remote);
  assert.ifError(again.error);
  assert.deepEqual(again.steps, ['curl', 'curl']);
  assert.equal(again.result.alreadyPublished, true);
  fs.unlinkSync(path.join(folder, 'published.json'));
  const { assets } = remote.release;
  for (const changed of [
    assets.map((asset) => (asset.name === DMG ? { ...asset, digest: 'sha256:other' } : asset)),
    assets.slice(1),
    [...assets, { ...assets[0], name: 'extra.zip' }],
  ]) {
    remote.release.assets = changed;
    const refused = publish(root, remote);
    assert.match(refused.error.message, /already published with different assets/);
    assert.deepEqual(refused.steps, []);
  }
  assert.equal(fs.existsSync(path.join(folder, 'published.json')), false);
});

test('publish keeps the draft when uploaded assets do not match', () => {
  const { root, remote } = publishable();
  remote.corrupt = DMG;
  const { error, steps } = publish(root, remote);
  assert.match(error.message, /Uploaded assets do not match/);
  assert.deepEqual(steps, ['push', 'create', 'upload']);
  assert.equal(remote.release.isDraft, true);
});

test('publish does not record success when the latest download differs', () => {
  const { root, remote, folder } = publishable();
  for (const name of ['SHA256SUMS', 'latest.json']) {
    remote.latest = { [name]: 'older release' };
    assert.match(
      publish(root, remote).error.message,
      new RegExp(`latest release does not serve release/1\\.2\\.3/${name}`),
    );
    assert.equal(fs.existsSync(path.join(folder, 'published.json')), false);
  }
});

// latest.json 이 있는 폴더의 게시는 위의 정상 순서 테스트가 확인한다.
test('publish accepts a release folder without update files', () => {
  const { root, remote, folder } = publishable();
  removeUpdateFiles(folder);
  const { error, steps, result } = publish(root, remote);
  assert.ifError(error);
  assert.deepEqual(steps, ['push', 'create', 'upload', 'edit', 'curl']);
  assert.equal(result.upload.includes('latest.json'), false);
});

test('publish notes start from the newest old lightweight tag', () => {
  const { root, remote } = publishable();
  git(root, 'tag', '-d', '1.2.2');
  git(root, 'tag', '1.2.1', 'HEAD~2');
  git(root, 'tag', '1.2.2', 'HEAD^');
  assert.ifError(publish(root, remote).error);
  assert.equal(remote.release.notes, '- 둘째 기능\n');
});

test('publish stops before any write when the remote conflicts or cannot be read', () => {
  const { root, remote } = publishable();
  const unrelated = git(root, 'commit-tree', 'HEAD^{tree}', '-m', 'unrelated');
  const stray = { name: 'stray.zip', size: 1, state: 'uploaded', digest: 'sha256:1' };
  for (const [state, expected] of [
    [{ tag: 'f'.repeat(40) }, /different object/],
    [{ master: unrelated }, /not an ancestor/],
    [{ master: 'f'.repeat(40) }, /not available locally/],
    [{ fail: 'auth' }, /auth failed/],
    // 읽기 실패를 "릴리스 없음" 으로 보고 초안을 만들면 안 된다
    [{ fail: 'view' }, /view failed/],
    [{ url: 'https://example.com/owner/repo.git' }, /github\.com/],
    [{ release: { isDraft: true, assets: [stray] } }, /stray\.zip/],
  ]) {
    const { error, steps } = publish(root, { ...remote, ...state });
    assert.match(error.message, expected);
    assert.deepEqual(steps, []);
  }
});

test('publish requires the verified local release of HEAD on master', () => {
  const cases = [
    [({ folder }) => fs.appendFileSync(path.join(folder, DMG), 'x'), /does not match SHA256SUMS/],
    [({ folder }) => fs.writeFileSync(path.join(folder, 'key.pem'), 'x'), /not listed/],
    [({ folder }) => fs.rmSync(folder, { recursive: true }), /Missing release\/1\.2\.3/],
    [({ root }) => git(root, 'branch', '-f', 'master', 'HEAD^'), /local master/],
    [
      ({ folder }) => {
        // 해시까지 맞춘 다른 커밋의 결과물도 거부한다
        const file = path.join(folder, 'manifest.json');
        const before = createHash('sha256').update(fs.readFileSync(file)).digest('hex');
        const text = JSON.stringify({
          ...JSON.parse(fs.readFileSync(file, 'utf8')),
          commit: 'f'.repeat(40),
        });
        fs.writeFileSync(file, text);
        const sums = path.join(folder, 'SHA256SUMS');
        const next = createHash('sha256').update(text).digest('hex');
        fs.writeFileSync(sums, fs.readFileSync(sums, 'utf8').replace(before, next));
      },
      /manifest\.json commit/,
    ],
  ];
  for (const [change, expected] of cases) {
    const state = publishable();
    git(state.root, 'switch', '-qc', 'feature');
    change(state);
    const { error, steps } = publish(state.root, state.remote);
    assert.match(error.message, expected);
    assert.deepEqual(steps, []);
  }
});

test('every command rejects updater variables before writes without exposing values', () => {
  const root = fixture();
  const before = fs.readFileSync(path.join(root, INFO_PLIST), 'utf8');
  const commit = git(root, 'rev-parse', 'HEAD');
  for (const key of ['MCAPTURE_BUILD_UPDATER', 'MCAPTURE_UPDATER_ENDPOINT'])
    for (const value of ['private-value', ''])
      for (const args of [['prepare', '3.0.0'], ['tag'], ['check'], ['macos'], ['publish']]) {
        const ctx = context(root);
        ctx.env[key] = value;
        assert.throws(
          () => main(args, ctx),
          (error) =>
            error.message.includes(`Unset ${key}`) && !error.message.includes('private-value'),
        );
        assert.deepEqual(ctx.calls, []);
      }
  assert.equal(fs.readFileSync(path.join(root, INFO_PLIST), 'utf8'), before);
  assert.equal(git(root, 'rev-parse', 'HEAD'), commit);
  assert.equal(git(root, 'tag', '--list'), '');
  assert.equal(fs.existsSync(path.join(root, 'release')), false);
});

test('origin URLs resolve to owner/repo without exposing credentials', () => {
  for (const url of [
    'https://github.com/owner/repo.git',
    'https://github.com/owner/repo',
    'https://token@github.com/owner/repo.git',
    'git@github.com:owner/repo.git',
    'ssh://git@github.com/owner/repo.git',
  ])
    assert.equal(githubRepository(url), 'owner/repo');
  assert.throws(
    () => githubRepository('https://secret-marker@example.com/owner/repo.git'),
    (error) => !error.message.includes('secret-marker'),
  );
});
