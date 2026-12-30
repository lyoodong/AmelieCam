// Swift 문법과 Xcode 프로젝트 연결을 검사한다. 맥 없이 확인할 수 있는 범위이며 빌드를 대신하지는 않는다.
// 사용법: node --liftoff-only Tools/check/check.js   (플래그가 없으면 문법 분석기를 최적화하다 메모리 부족으로 죽는다)
const fs = require('fs'), path = require('path'), Parser = require('web-tree-sitter');
const root = path.join(__dirname, '../..'), app = path.join(root, 'GRCam');
let failed = false;
const report = (ok, text) => { if (!ok) failed = true; console.log(ok ? 'ok  ' : 'FAIL', text); };

async function checkSwift() {
  await Parser.init();
  const parser = new Parser();
  parser.setLanguage(await Parser.Language.load(require.resolve('tree-sitter-wasms/out/tree-sitter-swift.wasm')));
  for (const file of fs.readdirSync(app).filter((name) => name.endsWith('.swift'))) {
    const errors = [];
    (function walk(node) {
      if (node.type === 'ERROR' || node.isMissing()) errors.push(`${node.startPosition.row + 1}행: ${node.text.slice(0, 60)}`);
      node.children.forEach(walk);
    })(parser.parse(fs.readFileSync(path.join(app, file), 'utf8')).rootNode);
    report(!errors.length, [file, ...errors].join('\n       '));
  }
}

function checkProject() {
  const file = path.join(root, 'GRCam.xcodeproj/project.pbxproj'), id = /^6B0C67[0-9A-F]{18}$/;
  const raw = require('xcode').project(file).parseSync().hash.project.objects, byType = {}, all = {};
  const add = (key, value) => { if (id.test(key)) { all[key] = value; (byType[value.isa] ??= {})[key] = value; } };
  for (const key in raw) id.test(key) ? add(key, raw[key]) : Object.entries(raw[key]).forEach(([k, v]) => add(k, v));
  const used = new Set(fs.readFileSync(file, 'utf8').match(/6B0C67[0-9A-F]{18}/g));
  const broken = [...used].filter((key) => !all[key]);
  report(!broken.length, `프로젝트 객체 ${Object.keys(all).length}개, 끊긴 참조 ${broken.length}개 ${broken}`);

  const headers = Object.values(byType.XCBuildConfiguration).map((config) => config.buildSettings.SWIFT_OBJC_BRIDGING_HEADER).filter(Boolean).map((name) => String(name).replace(/"/g, ''));
  report(headers.length === 2 && headers.every((name) => fs.existsSync(path.join(root, name))), `브리징 헤더: ${headers.join(', ')}`);

  // 이름이 어긋나면 빌드는 되지만 배경 흐림이 조용히 빠진다.
  const model = fs.readFileSync(path.join(app, 'LensBlur.swift'), 'utf8').match(/modelName = "(\w+)"/)[1];
  report(fs.existsSync(path.join(app, `${model}.mlpackage/Data/com.apple.CoreML/weights/weight.bin`)), `거리 추정 모델: ${model}`);

  // LUT가 빠지면 빌드도 되고 앱도 켜지지만, 고른 필름이 조용히 빠진다.
  const film = fs.readFileSync(path.join(app, 'Film.swift'), 'utf8'), folder = path.join(app, 'Assets.xcassets/LUT');
  const names = [...film.matchAll(/case \.(\w+): (\d+)$/gm)].flatMap(([, id, count]) => Array.from({ length: +count }, (_, i) => `${id}${i + 1}`));
  const whole = names.filter((name) => {
    const contents = path.join(folder, `${name}.dataset/Contents.json`), lut = path.join(folder, `${name}.dataset/${name}.lut`);
    return fs.existsSync(contents) && JSON.parse(fs.readFileSync(contents, 'utf8')).data[0].filename === `${name}.lut` && fs.existsSync(lut) && fs.statSync(lut).size === 33 ** 3 * 6;
  });
  const extra = fs.readdirSync(folder).filter((name) => name.endsWith('.dataset') && !names.includes(name.slice(0, -8)));
  report(names.length === 16 && whole.length === names.length && !extra.length, `필름 LUT ${whole.length}/${names.length}개: ${names.join(' ')}${extra.length ? ` / 쓰지 않는 파일 ${extra}` : ''}`);

  const plain = (text) => String(text).replace(/"/g, '');
  for (const [key, target] of Object.entries(byType.PBXNativeTarget)) {
    const name = plain(target.name);
    for (const config of all[target.buildConfigurationList].buildConfigurations.map((item) => all[item.value])) {
      const set = config.buildSettings, icon = plain(set.ASSETCATALOG_COMPILER_APPICON_NAME);
      report(fs.existsSync(path.join(app, 'Assets.xcassets', `${icon}.appiconset/AppIcon.png`)),
        `${name} ${config.name}: ${plain(set.INFOPLIST_KEY_CFBundleDisplayName)}, ${set.PRODUCT_BUNDLE_IDENTIFIER}, ${icon}`);
    }
    const scheme = fs.readFileSync(path.join(root, `GRCam.xcodeproj/xcshareddata/xcschemes/${name}.xcscheme`), 'utf8');
    report(scheme.includes(key), `${name} 스키마`);
  }
}

checkSwift().then(checkProject).then(() => process.reallyExit(failed ? 1 : 0),
  (error) => { console.error(error); process.reallyExit(1); });
