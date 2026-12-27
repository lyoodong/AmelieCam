// 시험 페이지에 들어 있는 wasm 엔진으로 같은 이미지를 처리한다. engine.py가 부른다.
// 사용법: node wasm.mjs GradeTester.html 입력.rgba 폭 높이 (룩.cube 출력)...
import fs from 'fs';
const [page, input, width, height, ...pairs] = process.argv.slice(2);
const encoded = fs.readFileSync(page, 'utf8').match(/WASM = "([^"]+)"/)[1];
const engine = (await WebAssembly.instantiate(Buffer.from(encoded, 'base64'), {})).instance.exports;
engine._initialize?.();
const put = (data) => { const at = engine.malloc(data.length); new Uint8Array(engine.memory.buffer).set(data, at); return at; };
const source = put(fs.readFileSync(input));
for (let i = 0; i < pairs.length; i += 2) {
  const cube = fs.readFileSync(pairs[i]), text = put(cube);
  if (!engine.tester_load(text, cube.length)) throw new Error(`${pairs[i]}를 읽을 수 없습니다`);
  engine.free(text);
  const at = engine.tester_render(source, +width, +height, 0, 1), rows = engine.tester_crop_height();
  fs.writeFileSync(pairs[i + 1], new Uint8Array(engine.memory.buffer, at, width * rows * 4));
  engine.free(at);
}
