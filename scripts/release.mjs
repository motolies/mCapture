import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import * as fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
/** 앱 버전을 적는 유일한 파일 */
const INFO_PLIST = 'Resources/Info.plist';
const APP_ICON = 'Resources/AppIcon.icns';
/** DMG 에 함께 싣는 설치 안내의 저장소 원본 */
const INSTALL_GUIDE = 'docs/설치-안내.md';
const APP_NAME = 'mCapture.app';
const EXECUTABLE = 'mCapture';
const BUNDLE_IDENTIFIER = 'com.motolies.mcapture';
const MINIMUM_SYSTEM_VERSION = '15.0';
const TARGET = 'aarch64-apple-darwin';
const MASTER = 'refs/heads/master';
/** 릴리스 태그는 버전과 같은 이름이다. 앞에 v 를 붙이지 않는다. */
const TAG_PATTERN = /^\d+\.\d+\.\d+$/;
/** 여러 앱이 함께 쓰는 통일 코드 서명 인증서의 CN. scripts/signing-identity.swift 의 commonName 과 같아야 한다. */
const SIGNING_NAME = 'motolies';
/** 게시를 끝까지 확인한 뒤 릴리스 폴더에 남기는 기록 */
const PUBLISH_RECORD = 'published.json';
/** 설치된 앱이 업데이트를 찾는 GitHub Releases 주소 */
const RELEASES_URL = 'https://github.com/motolies/mCapture/releases';
/** 최신 릴리스에서 앱이 읽는 업데이트 안내 파일 */
const UPDATE_MANIFEST = 'latest.json';
/** 앱이 업데이트할 때 내려받는 묶음 */
const UPDATE_ARCHIVE = 'mCapture.app.tar.gz';
/** 인앱 업데이터의 빌드·리허설 변수. 릴리스를 부르는 셸에는 없어야 한다. */
const UPDATER_KEYS = ['MCAPTURE_BUILD_UPDATER', 'MCAPTURE_UPDATER_ENDPOINT'];

/** 셸 해석 없이 명령을 실행하며 실패를 다음 단계로 넘기지 않는다. */
function command(program, args, options = {}) {
  const result = spawnSync(program, args, {
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
    ...options,
  });
  if (result.error) throw new Error(`${program}: ${result.error.message}`);
  if (result.status !== 0)
    throw new Error(`${program} failed (${result.status}): ${(result.stderr ?? '').trim()}`);
  return (result.stdout ?? '').trim();
}

/** 릴리스 버전은 macOS 메타데이터에 그대로 기록할 정규 X.Y.Z만 받는다. */
export function validateVersion(version) {
  if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(version ?? ''))
    throw new Error('Version must be X.Y.Z without leading zeroes or prerelease/build suffixes.');
  return version;
}

/** 업데이터 변수가 남은 셸에서는 어떤 명령도 시작하지 않는다. 빈 값도 막고, 값은 오류에 싣지 않는다. */
export function checkReleaseEnvironment(env) {
  for (const key of UPDATER_KEYS)
    if (env[key] !== undefined) throw new Error(`Unset ${key} before releasing.`);
}

/** plist 의 버전 값 하나만 읽거나 바꾼다. 나머지 글자(주석·들여쓰기)는 그대로 둔다. */
function plistVersion(text, version) {
  const keys = text.match(/<key>CFBundleShortVersionString<\/key>/g) ?? [];
  const pattern = /(<key>CFBundleShortVersionString<\/key>\s*<string>)([^<]*)(<\/string>)/;
  const match = pattern.exec(text);
  if (keys.length !== 1 || !match)
    throw new Error(`Expected one CFBundleShortVersionString in ${INFO_PLIST}.`);
  if (version === undefined) return match[2];
  return text.replace(pattern, (_match, before, _old, after) => `${before}${version}${after}`);
}

/** 버전 파일을 검증한 뒤 바꿀 내용을 만든다. 파일은 쓰지 않는다. */
export function versionUpdates(root, version) {
  validateVersion(version);
  const text = fs.readFileSync(path.join(root, INFO_PLIST), 'utf8');
  validateVersion(plistVersion(text));
  return new Map([[INFO_PLIST, plistVersion(text, version)]]);
}

/** 태그를 만들거나 빌드하기 전에 현재 버전을 읽고 형식을 확인한다. */
export function checkVersions(root) {
  return validateVersion(plistVersion(fs.readFileSync(path.join(root, INFO_PLIST), 'utf8')));
}

/** 추적 파일과 추적되지 않은 일반 파일까지 확인해 태그와 다른 소스를 빌드하지 않는다. */
function cleanHead(run, root) {
  if (run('git', ['status', '--porcelain=v1', '--untracked-files=normal'], { cwd: root }))
    throw new Error('Release requires a clean working tree (including untracked files).');
  return run('git', ['rev-parse', 'HEAD'], { cwd: root });
}

/** HEAD 를 가리키는 릴리스 태그 이름을 모두 돌려준다. */
function headReleaseTags(run, root) {
  return run('git', ['tag', '--points-at', 'HEAD'], { cwd: root })
    .split(/\r?\n/)
    .filter((tag) => TAG_PATTERN.test(tag));
}

/** HEAD의 릴리스 태그가 하나이며 annotated tag이고 버전이 일치하는지 확인한다. */
export function checkTag(run, root, version) {
  const tags = headReleaseTags(run, root);
  if (tags.length !== 1 || tags[0] !== version)
    throw new Error(`HEAD must have exactly one release tag: ${version}`);
  if (run('git', ['cat-file', '-t', `refs/tags/${tags[0]}`], { cwd: root }) !== 'tag')
    throw new Error(`${tags[0]} must be an annotated tag.`);
  return tags[0];
}

/** 공개 pin과 키체인의 실제 서명 identity를 대조하며 암호를 읽거나 출력하지 않는다. */
export function checkIdentity(run, root, now = new Date()) {
  const pin = JSON.parse(
    fs.readFileSync(path.join(root, 'packaging/signing-identity.json'), 'utf8'),
  );
  if (
    pin.schemaVersion !== 1 ||
    pin.commonName !== SIGNING_NAME ||
    !/^[A-F0-9]{40}$/.test(pin.sha1) ||
    !/^[A-F0-9]{64}$/.test(pin.sha256)
  )
    throw new Error('Invalid signing identity pin. Restore packaging/signing-identity.json.');
  if (!(Date.parse(pin.notAfter) > now.getTime())) throw new Error('Signing identity has expired.');
  const state = JSON.parse(
    run('swift', ['-suppress-warnings', 'scripts/signing-identity.swift', 'status', '--json'], {
      cwd: root,
    }),
  );
  if (
    state.status !== 'ready' ||
    ['commonName', 'sha1', 'sha256', 'notAfter'].some((key) => state[key] !== pin[key])
  )
    throw new Error(
      'Signing identity is missing, ambiguous, untrusted, or does not match the pin.',
    );
  return pin;
}

/** 파일을 스트림 없이 해시하고 공개 검증용 SHA-256 문자열로 반환한다. */
function sha256(file) {
  return createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

/** 번들에 든 파일이 저장소 원본과 같은지 확인한다. */
function verifyCopy(bundled, source, name) {
  if (!fs.existsSync(bundled) || sha256(bundled) !== sha256(source))
    throw new Error(`Bundled ${name} is missing or differs from the repository.`);
}

/** 업데이터를 켜는 공식 빌드 표시가 불리언 true 인지 확인한다. 앱은 문자열 "true" 를 표시로 보지 않는다. */
function verifyOfficialBuild(run, plist) {
  const message = 'The app was not built as an official release (MCaptureUpdater).';
  let value;
  try {
    value = run('/usr/bin/plutil', [
      '-extract',
      'MCaptureUpdater',
      'raw',
      '-expect',
      'bool',
      '-o',
      '-',
      plist,
    ]);
  } catch (cause) {
    // 키가 없거나 형식이 다르면 plutil 이 실패한다
    throw new Error(message, { cause });
  }
  if (value !== 'true') throw new Error(message);
}

/** 최종 앱의 버전·빌드 커밋·공식 빌드 표시·아키텍처·아이콘·서명과 내장 leaf 인증서를 검증한다. */
export function verifyApp(run, app, expected, scratch) {
  const plist = path.join(app, 'Contents/Info.plist');
  const get = (key) => run('/usr/bin/plutil', ['-extract', key, 'raw', '-o', '-', plist]);
  if (get('CFBundleShortVersionString') !== expected.version)
    throw new Error(`CFBundleShortVersionString does not match ${expected.version}.`);
  if (get('CFBundleIdentifier') !== BUNDLE_IDENTIFIER)
    throw new Error('Unexpected bundle identifier.');
  if (get('LSMinimumSystemVersion') !== MINIMUM_SYSTEM_VERSION)
    throw new Error('Unexpected minimum macOS version.');
  if (get('CFBundleExecutable') !== EXECUTABLE) throw new Error('Unexpected bundle executable.');
  // 커밋하지 않은 변경으로 빌드하면 build-app.sh 가 `-dirty` 를 붙인다
  const built = get('MCaptureGitCommit');
  if (!/^[a-f0-9]{7,40}$/.test(built) || !expected.commit.startsWith(built))
    throw new Error(`MCaptureGitCommit (${built}) does not match HEAD.`);
  verifyOfficialBuild(run, plist);
  const binary = path.join(app, 'Contents/MacOS', EXECUTABLE);
  if (run('/usr/bin/lipo', ['-archs', binary]).trim() !== 'arm64')
    throw new Error('Release must contain only arm64.');
  verifyCopy(
    path.join(app, 'Contents/Resources/AppIcon.icns'),
    path.join(expected.root, APP_ICON),
    'AppIcon.icns',
  );
  run('/usr/bin/codesign', ['--verify', '--deep', '--strict', app]);
  const prefix = path.join(fs.mkdtempSync(path.join(scratch, 'certificate-')), 'leaf-');
  run('/usr/bin/codesign', ['--display', `--extract-certificates=${prefix}`, app]);
  const cert = `${prefix}0`;
  if (!fs.existsSync(cert) || sha256(cert).toUpperCase() !== expected.identity.sha256)
    throw new Error('Embedded signing certificate does not match the pinned identity.');
  return { binarySha256: sha256(binary) };
}

/** DMG를 읽기 전용으로 붙여 설치 안내와 안에 든 앱까지 확인한 뒤 반드시 해제한다. */
export function verifyDmg(run, dmg, expected, scratch, appInfo) {
  run('/usr/bin/hdiutil', ['verify', dmg]);
  const mount = path.join(scratch, 'mount');
  fs.mkdirSync(mount);
  let mounted = false;
  try {
    run('/usr/bin/hdiutil', ['attach', '-readonly', '-nobrowse', '-mountpoint', mount, dmg]);
    mounted = true;
    if (fs.readlinkSync(path.join(mount, 'Applications')) !== '/Applications')
      throw new Error('DMG must contain an Applications link.');
    const guide = path.basename(INSTALL_GUIDE);
    verifyCopy(path.join(mount, guide), path.join(expected.root, INSTALL_GUIDE), guide);
    const contents = verifyApp(run, path.join(mount, APP_NAME), expected, scratch);
    if (contents.binarySha256 !== appInfo.binarySha256)
      throw new Error('DMG contains a different application binary.');
  } finally {
    if (mounted) run('/usr/bin/hdiutil', ['detach', mount]);
  }
}

/**
 * 검증을 마친 앱을 업데이트용으로 묶는다. 확장 속성은 `._` 부속 파일로 들어가 풀 때 서명을 깰 수 있어 빼고,
 * 공개하는 파일이라 빌드한 사람의 계정 이름도 넣지 않는다. update-rehearsal.sh 도 같은 인자를 쓴다.
 */
function createUpdaterArchive(run, app, archive) {
  run('/usr/bin/tar', [
    '--no-mac-metadata',
    '--no-xattrs',
    '--no-acls',
    '--numeric-owner',
    '-czf',
    archive,
    '-C',
    path.dirname(app),
    path.basename(app),
  ]);
}

/** 묶음을 앱의 업데이터처럼 다시 풀어, 안의 앱이 DMG 의 앱과 같은 검사를 통과하고 실행 파일도 같은지 확인한다. */
export function verifyUpdaterArchive(run, archive, expected, scratch, appInfo) {
  const directory = path.join(scratch, 'updater');
  fs.mkdirSync(directory);
  run('/usr/bin/tar', ['-xzf', archive, '-C', directory]);
  if (fs.readdirSync(directory).join() !== APP_NAME)
    throw new Error(`Updater archive must contain only ${APP_NAME}.`);
  const contents = verifyApp(run, path.join(directory, APP_NAME), expected, scratch);
  if (contents.binarySha256 !== appInfo.binarySha256)
    throw new Error('Updater archive contains a different application binary.');
}

/** 인앱 업데이터를 켜는 빌드 환경을 만든다. 변형은 make-dmg.sh 가 production 으로 직접 정한다. */
function buildEnvironment(env) {
  const result = { ...env, MCAPTURE_BUILD_UPDATER: '1' };
  delete result.MCAPTURE_VARIANT;
  return result;
}

/** 프로세스가 살아 있는지 신호를 보내지 않고 확인한다. 권한이 없다는 답도 살아 있는 것으로 본다. */
function processAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === 'EPERM';
  }
}

/**
 * 릴리스 잠금을 잡고 { fd, lock }을 돌려준다. 잠금 파일에는 이 프로세스의 PID를 적는다.
 * 남은 잠금의 PID가 끝난 프로세스면 잠금을 넘겨받고, 살아 있거나 PID를 읽을 수 없으면(옛 빈 잠금 포함)
 * 지우지 않고 PID와 경로를 담아 실패한다. 잠금을 잡은 뒤에는 남은 `.staging-*` 폴더를 지운다:
 * staging 은 잠금 안에서만 만들므로 지금 남은 것은 끝난 실행의 찌꺼기다.
 */
function acquireReleaseLock(releases) {
  const lock = path.join(releases, '.release.lock');
  for (let attempt = 0; attempt < 3; attempt += 1) {
    let fd;
    try {
      fd = fs.openSync(lock, 'wx', 0o600);
    } catch (error) {
      if (error.code !== 'EEXIST') throw error;
    }
    if (fd !== undefined) {
      try {
        fs.writeSync(fd, `${process.pid}\n`);
        for (const name of fs.readdirSync(releases))
          if (name.startsWith('.staging-'))
            fs.rmSync(path.join(releases, name), { recursive: true, force: true });
      } catch (error) {
        fs.closeSync(fd);
        fs.unlinkSync(lock);
        throw error;
      }
      return { fd, lock };
    }
    let text;
    try {
      text = fs.readFileSync(lock, 'utf8');
    } catch (error) {
      if (error.code === 'ENOENT') continue; // 방금 풀렸다
      throw error;
    }
    const owner = /^([1-9]\d*)\n?$/.exec(text)?.[1];
    if (owner === undefined)
      throw new Error(
        `Release lock has no owner PID: ${lock}. Remove it only if no release is running.`,
      );
    if (processAlive(Number(owner)))
      throw new Error(`Another release is running (PID ${owner}): ${lock}`);
    fs.rmSync(lock, { force: true });
  }
  throw new Error(`Could not take over the release lock: ${lock}`);
}

/** 검증된 결과를 임시 폴더에서 완성한 뒤 버전 디렉터리로 한 번만 옮긴다. */
function packageMacos(ctx, info) {
  const { root, run } = ctx;
  const releases = path.join(root, 'release');
  fs.mkdirSync(releases, { recursive: true });
  const output = path.join(releases, info.tag);
  if (fs.existsSync(output)) throw new Error(`Release already exists: release/${info.tag}`);
  const { fd, lock } = acquireReleaseLock(releases);
  let stage;
  try {
    stage = fs.mkdtempSync(path.join(releases, `.staging-${info.tag}-`));
    const dmgName = `mCapture-${info.version}.dmg`;
    const builtApp = path.join(root, 'build', APP_NAME);
    const builtDmg = path.join(root, 'build', dmgName);
    // 빌드가 결과를 만들지 못했을 때 옛 결과를 집어 오지 않도록 먼저 지운다
    for (const old of [builtApp, builtDmg]) fs.rmSync(old, { recursive: true, force: true });
    run(path.join(root, 'scripts/make-dmg.sh'), [], {
      cwd: root,
      stdio: 'inherit',
      env: buildEnvironment(ctx.env),
    });
    const app = path.join(stage, APP_NAME);
    fs.cpSync(builtApp, app, {
      recursive: true,
      preserveTimestamps: true,
      dereference: false,
      verbatimSymlinks: true,
      errorOnExist: true,
    });
    fs.copyFileSync(builtDmg, path.join(stage, dmgName), fs.constants.COPYFILE_EXCL);
    const archive = path.join(stage, UPDATE_ARCHIVE);
    const scratchRoot = path.join(root, 'build/tmp');
    fs.mkdirSync(scratchRoot, { recursive: true });
    const scratch = fs.mkdtempSync(path.join(scratchRoot, 'release-verify-'));
    let appInfo;
    try {
      const expected = { ...info, root };
      appInfo = verifyApp(run, app, expected, scratch);
      verifyDmg(run, path.join(stage, dmgName), expected, scratch, appInfo);
      createUpdaterArchive(run, app, archive);
      verifyUpdaterArchive(run, archive, expected, scratch, appInfo);
    } finally {
      fs.rmSync(scratch, { recursive: true, force: true });
    }
    if (
      cleanHead(run, root) !== info.commit ||
      checkTag(run, root, checkVersions(root)) !== info.tag
    )
      throw new Error('Source changed during the release build.');
    const archiveSha256 = sha256(archive);
    const latest = {
      schemaVersion: 1,
      version: info.version,
      notes: releaseNotes(ctx, info),
      pub_date: ctx.now.toISOString(),
      platforms: {
        'darwin-aarch64': {
          // 받는 도중 새 릴리스가 나와도 안내와 파일이 어긋나지 않도록 latest 가 아닌 태그 주소를 쓴다
          url: `${RELEASES_URL}/download/${info.tag}/${UPDATE_ARCHIVE}`,
          sha256: archiveSha256,
          size: fs.statSync(archive).size,
        },
      },
    };
    fs.writeFileSync(path.join(stage, UPDATE_MANIFEST), `${JSON.stringify(latest, null, 2)}\n`);
    const manifest = {
      schemaVersion: 1,
      product: 'mCapture',
      version: info.version,
      tag: info.tag,
      commit: info.commit,
      target: TARGET,
      bundleIdentifier: BUNDLE_IDENTIFIER,
      minimumSystemVersion: MINIMUM_SYSTEM_VERSION,
      signing: info.identity,
      notarized: false,
      executableSha256: appInfo.binarySha256,
      dmgSha256: sha256(path.join(stage, dmgName)),
      updater: { archive: UPDATE_ARCHIVE, archiveSha256 },
    };
    fs.writeFileSync(path.join(stage, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
    const sums = [
      dmgName,
      UPDATE_ARCHIVE,
      UPDATE_MANIFEST,
      'manifest.json',
      `${APP_NAME}/Contents/MacOS/${EXECUTABLE}`,
    ].map((name) => `${sha256(path.join(stage, name))}  ${name}\n`);
    fs.writeFileSync(path.join(stage, 'SHA256SUMS'), sums.join(''));
    if (fs.existsSync(output)) throw new Error(`Release already exists: release/${info.tag}`);
    fs.renameSync(stage, output);
    stage = undefined;
    return { ...info, output: path.relative(root, output) };
  } finally {
    if (stage) fs.rmSync(stage, { recursive: true, force: true });
    fs.closeSync(fd);
    fs.unlinkSync(lock);
  }
}

/** 폴더의 최상위 일반 파일 이름. 게시 기록과 Finder 가 만드는 점 파일(.DS_Store 등)은 올리지 않는다. */
function releaseFileNames(directory) {
  return fs
    .readdirSync(directory, { withFileTypes: true })
    .filter(
      (entry) => entry.isFile() && !entry.name.startsWith('.') && entry.name !== PUBLISH_RECORD,
    )
    .map((entry) => entry.name)
    .sort();
}

/**
 * 로컬 릴리스 폴더가 이 커밋의 검증된 결과 그대로인지 확인하고 올릴 파일의 이름·크기·해시를 돌려준다.
 * SHA256SUMS 에 없는 파일은 패키징이 만든 것이 아니므로 공개 저장소에 올리지 않고 중단한다.
 */
function checkReleaseFolder(root, info) {
  const relative = `release/${info.tag}`;
  const directory = path.join(root, relative);
  if (!fs.existsSync(directory))
    throw new Error(`Missing ${relative}. Run npm run release:macos first.`);
  const files = releaseFileNames(directory).map((name) => {
    const file = path.join(directory, name);
    return { name, size: fs.statSync(file).size, sha256: sha256(file) };
  });
  for (const name of ['SHA256SUMS', 'manifest.json'])
    if (!files.some((file) => file.name === name)) throw new Error(`Missing ${relative}/${name}.`);
  const sums = fs.readFileSync(path.join(directory, 'SHA256SUMS'), 'utf8').trim();
  const listed = new Map();
  for (const line of sums.split(/\r?\n/)) {
    const match = /^([a-f0-9]{64}) {2}(.+)$/.exec(line);
    if (!match) throw new Error(`Malformed line in ${relative}/SHA256SUMS.`);
    // 앱 번들 안의 파일은 올리지 않으므로 최상위 파일만 대조한다
    if (!match[2].includes('/')) listed.set(match[2], match[1]);
  }
  for (const [name, hash] of listed)
    if (files.find((file) => file.name === name)?.sha256 !== hash)
      throw new Error(`${relative}/${name} is missing or does not match SHA256SUMS.`);
  for (const { name } of files)
    if (name !== 'SHA256SUMS' && !listed.has(name))
      throw new Error(`${relative}/${name} is not listed in SHA256SUMS.`);
  const manifest = JSON.parse(fs.readFileSync(path.join(directory, 'manifest.json'), 'utf8'));
  for (const key of ['commit', 'tag', 'version'])
    if (manifest[key] !== info[key])
      throw new Error(`${relative}/manifest.json ${key} does not match HEAD.`);
  return { relative, files };
}

/** origin 주소(https·ssh)에서 GitHub 의 owner/repo 를 얻는다. 주소에 인증 정보가 있을 수 있어 오류에 싣지 않는다. */
export function githubRepository(url) {
  const match =
    /^(?:https:\/\/(?:[^@/]+@)?github\.com\/|ssh:\/\/git@github\.com\/|git@github\.com:)([\w.-]+)\/([\w.-]+?)(?:\.git)?\/?$/.exec(
      url,
    );
  if (!match) throw new Error('origin must be a github.com repository.');
  return `${match[1]}/${match[2]}`;
}

/** 로컬 ref 를 바꾸지 않고 원격 master·태그를 읽어, 빨리 감기로 올릴 수 있고 태그가 어긋나지 않았는지 확인한다. */
function readRemoteRefs(ctx, info) {
  const git = (...args) => ctx.run('git', args, { cwd: ctx.root });
  const tagRef = `refs/tags/${info.tag}`;
  const refs = new Map(
    git('ls-remote', 'origin', MASTER, tagRef)
      .split(/\r?\n/)
      .filter(Boolean)
      .map((line) => line.split('\t').reverse()),
  );
  const master = refs.get(MASTER);
  if (master && master !== info.commit) {
    try {
      git('merge-base', '--is-ancestor', master, info.commit);
    } catch (cause) {
      throw new Error(
        `origin/master (${master}) is not an ancestor of HEAD or is not available locally.`,
        { cause },
      );
    }
  }
  const tag = refs.get(tagRef);
  if (tag && tag !== git('rev-parse', tagRef))
    throw new Error(`Remote tag ${info.tag} points to a different object.`);
  return { master, tag };
}

/** 릴리스 상태를 읽는다. "없음" 이라는 답만 undefined 로 보고, 통신 실패 등 다른 오류는 그대로 올린다. */
function readRelease(ctx, repository, tag) {
  try {
    return JSON.parse(
      ctx.run(
        'gh',
        [
          'release',
          'view',
          tag,
          '--repo',
          repository,
          '--json',
          'isDraft,tagName,url,publishedAt,assets',
        ],
        { cwd: ctx.root },
      ),
    );
  } catch (error) {
    if (/release not found/.test(error.message)) return undefined;
    throw error;
  }
}

/** 원격 자산이 업로드를 마쳤고 로컬 파일과 크기·해시가 같은지 본다. */
function sameAsset(asset, file) {
  return (
    asset?.state === 'uploaded' &&
    asset.size === file.size &&
    asset.digest === `sha256:${file.sha256}`
  );
}

/** 원격 자산이 로컬 파일과 다른 이름을 돌려준다. 로컬에 없는 원격 자산도 다른 것으로 본다. */
function differingAssets(release, files) {
  const assets = new Map(release.assets.map((asset) => [asset.name, asset]));
  return [
    ...files.filter((file) => !sameAsset(assets.get(file.name), file)).map((file) => file.name),
    ...extraAssets(release, files),
  ];
}

/** 로컬 릴리스 폴더에 없는 원격 자산 이름 */
function extraAssets(release, files) {
  return release.assets
    .map((asset) => asset.name)
    .filter((name) => !files.some((file) => file.name === name));
}

/** 직전 릴리스 태그 이후의 커밋 제목 목록. 옛 lightweight 태그도 범위의 시작으로 쓴다. */
function releaseNotes(ctx, info) {
  const git = (...args) => ctx.run('git', args, { cwd: ctx.root });
  const previous = git('tag', '--list', '--merged', 'HEAD', '--sort=-v:refname')
    .split(/\r?\n/)
    .find((name) => TAG_PATTERN.test(name) && name !== info.tag);
  return git('log', '--format=- %s', ...(previous ? [`${previous}..HEAD`] : ['-1', 'HEAD']));
}

/** HEAD 커밋 제목과 직전 릴리스 이후의 커밋 제목 목록으로 초안을 만든다. 본문 파일은 끝나면 지운다. */
function createDraft(ctx, info, repository) {
  const title = ctx.run('git', ['log', '-1', '--format=%s', 'HEAD'], { cwd: ctx.root });
  const notes = releaseNotes(ctx, info);
  const scratchRoot = path.join(ctx.root, 'build/tmp');
  fs.mkdirSync(scratchRoot, { recursive: true });
  const scratch = fs.mkdtempSync(path.join(scratchRoot, 'release-notes-'));
  try {
    const file = path.join(scratch, 'notes.md');
    fs.writeFileSync(file, `${notes}\n`);
    ctx.run(
      'gh',
      [
        'release',
        'create',
        info.tag,
        '--repo',
        repository,
        '--draft',
        '--verify-tag',
        '--title',
        title,
        '--notes-file',
        file,
      ],
      { cwd: ctx.root },
    );
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

/**
 * 만들어 둔 로컬 릴리스를 GitHub 에 게시한다. 확정 지점은 초안을 게시로 바꾸는 한 번뿐이다.
 * 매번 원격 상태를 읽어 끝난 일은 건너뛰므로, 어디서 실패했든 같은 명령을 다시 실행하면 이어진다.
 * 태그 이동·릴리스 삭제·강제 push 는 하지 않으며, 원격이 로컬과 어긋나면 고치지 않고 중단한다.
 */
function publishRelease(ctx, info) {
  const { root, run } = ctx;
  if (run('git', ['rev-parse', MASTER], { cwd: root }) !== info.commit)
    throw new Error('HEAD must be the same commit as the local master branch.');
  const { relative, files } = checkReleaseFolder(root, info);
  run('gh', ['auth', 'status', '--active', '--hostname', 'github.com'], { cwd: root });

  const repository = githubRepository(run('git', ['remote', 'get-url', 'origin'], { cwd: root }));
  const remote = readRemoteRefs(ctx, info);
  let release = readRelease(ctx, repository, info.tag);
  const published = release?.isDraft === false;
  if (published) {
    const different = differingAssets(release, files);
    if (different.length)
      throw new Error(
        `${info.tag} is already published with different assets: ${different.join(', ')}`,
      );
    if (!remote.tag) throw new Error(`${info.tag} is published but its remote tag is missing.`);
  } else if (release) {
    const extra = extraAssets(release, files);
    if (extra.length)
      throw new Error(`Draft ${info.tag} has assets not in ${relative}: ${extra.join(', ')}`);
  }
  const uploaded = (file) =>
    sameAsset(
      release?.assets.find((asset) => asset.name === file.name),
      file,
    );
  const names = (list) => list.map((file) => file.name);
  // dry-run 이면 할 일, 아니면 이번 실행에서 한 일이다
  const result = {
    ...info,
    repository,
    alreadyPublished: published,
    push: !published && (remote.master !== info.commit || !remote.tag),
    createDraft: !release,
    upload: names(files.filter((file) => !uploaded(file))),
    skip: names(files.filter(uploaded)),
    publish: !published,
  };
  if (info.dryRun) return result;

  if (!published) {
    if (result.push)
      run('git', ['push', '--atomic', 'origin', `${MASTER}:${MASTER}`, `refs/tags/${info.tag}`], {
        cwd: root,
      });
    if (result.createDraft) createDraft(ctx, info, repository);
    if (result.upload.length)
      run(
        'gh',
        [
          'release',
          'upload',
          info.tag,
          // gh 는 경로의 '#' 뒤를 표시 이름으로 읽으므로 저장소 기준 상대 경로를 넘긴다
          ...result.upload.map((name) => `${relative}/${name}`),
          '--repo',
          repository,
          '--clobber',
        ],
        { cwd: root },
      );
    release = readRelease(ctx, repository, info.tag);
    if (!release) throw new Error(`Draft ${info.tag} was not found after uploading.`);
    const different = differingAssets(release, files);
    if (different.length)
      throw new Error(`Uploaded assets do not match ${relative}: ${different.join(', ')}`);
    run('gh', ['release', 'edit', info.tag, '--repo', repository, '--draft=false', '--latest'], {
      cwd: root,
    });
    // 초안의 주소는 임시 주소라서 게시한 뒤의 주소와 시각을 다시 읽는다
    release = readRelease(ctx, repository, info.tag);
    if (release?.isDraft !== false) throw new Error(`${info.tag} is still not published.`);
  }

  // 업데이트 안내 파일을 만들지 않은 릴리스 폴더에는 latest.json 이 없다
  for (const name of ['SHA256SUMS', UPDATE_MANIFEST]) {
    if (!files.some((file) => file.name === name)) continue;
    const url = `https://github.com/${repository}/releases/latest/download/${name}`;
    const local = fs.readFileSync(path.join(root, relative, name), 'utf8');
    if (run('curl', ['-fsSL', url], { cwd: root }).trim() !== local.trim())
      throw new Error(`The latest release does not serve ${relative}/${name}.`);
  }
  const record = {
    schemaVersion: 1,
    tag: info.tag,
    commit: info.commit,
    url: release.url,
    publishedAt: release.publishedAt,
    assets: files.map((file) => ({ name: file.name, sha256: file.sha256 })),
  };
  fs.writeFileSync(
    path.join(root, relative, PUBLISH_RECORD),
    `${JSON.stringify(record, null, 2)}\n`,
  );
  return { ...result, url: release.url, record: `${relative}/${PUBLISH_RECORD}` };
}

/** 릴리스 준비·검사·로컬 태그·macOS 패키징·GitHub 게시의 공통 진입점이다. */
export function main(args, options = {}) {
  const ctx = {
    root: ROOT,
    run: command,
    env: process.env,
    platform: process.platform,
    arch: process.arch,
    now: new Date(),
    ...options,
  };
  checkReleaseEnvironment(ctx.env);
  const dryRun = args.includes('--dry-run');
  const values = args.filter((value) => value !== '--dry-run');
  const [action, versionArg, ...rest] = values;
  if (
    !['prepare', 'check', 'tag', 'macos', 'publish'].includes(action) ||
    rest.length ||
    (action !== 'prepare' && versionArg !== undefined)
  )
    throw new Error('Usage: release.mjs prepare X.Y.Z|check|tag|macos|publish [--dry-run]');
  if (action === 'prepare') {
    const updates = versionUpdates(ctx.root, versionArg);
    if (!dryRun) {
      cleanHead(ctx.run, ctx.root);
      for (const [file, text] of updates) fs.writeFileSync(path.join(ctx.root, file), text);
    }
    return { action, version: versionArg, dryRun, files: [...updates.keys()] };
  }
  const version = checkVersions(ctx.root);
  const commit = cleanHead(ctx.run, ctx.root);
  if (action === 'tag') {
    const tag = version;
    const existing = ctx.run('git', ['tag', '--list', tag], { cwd: ctx.root });
    if (existing) throw new Error(`Tag already exists: ${tag}`);
    if (headReleaseTags(ctx.run, ctx.root).length)
      throw new Error('HEAD already has a release tag.');
    if (!dryRun)
      ctx.run(
        'git',
        ['-c', 'tag.gpgSign=false', 'tag', '-a', tag, '-m', `mCapture ${tag}`, commit],
        { cwd: ctx.root },
      );
    return { action, version, tag, commit, dryRun, pushed: false };
  }
  const tag = checkTag(ctx.run, ctx.root, version);
  // 이미 만든 결과를 올리기만 하므로 서명 키와 Apple Silicon 이 필요 없다
  if (action === 'publish') return publishRelease(ctx, { action, version, tag, commit, dryRun });
  if (ctx.platform !== 'darwin' || ctx.arch !== 'arm64')
    throw new Error('Release requires a native Apple Silicon macOS host.');
  const identity = checkIdentity(ctx.run, ctx.root, ctx.now);
  const info = { action, version, tag, commit, identity, dryRun };
  if (action === 'check' || dryRun) return { ...info, output: `release/${tag}`, target: TARGET };
  return packageMacos(ctx, info);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    console.log(JSON.stringify(main(process.argv.slice(2)), null, 2));
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exitCode = 1;
  }
}
