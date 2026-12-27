// 사진을 여러 LUT로 처리해 옆으로 나란히 붙인 PNG를 만든다. 룩을 고칠 때 눈으로 비교하는 용도.
// 사용법: node Tools/check/compare.js 출력.png 이전.cube,새.cube 사진.jpg,사진.png
const fs = require('fs'), os = require('os'), path = require('path'), { execFileSync } = require('child_process');
const { PNG } = require('pngjs'), jpeg = require('jpeg-js');
const [output, luts, photos] = process.argv.slice(2), root = path.join(__dirname, '../..');
const WIDTH = 460, GAP = 8, folder = fs.mkdtempSync(path.join(os.tmpdir(), 'compare-'));
try {
  const render = path.join(folder, 'render');
  execFileSync('gcc', ['-O3', '-I', path.join(root, 'AmelieCam'), path.join(__dirname, 'render.c'),
    path.join(root, 'AmelieCam/film_engine.c'), '-o', render]);
  const sources = photos.split(',').map((file, i) => {
    const data = fs.readFileSync(file), image = data[0] === 0xff ? jpeg.decode(data) : PNG.sync.read(data), raw = path.join(folder, `${i}.rgba`);
    fs.writeFileSync(raw, image.data);
    return [raw, String(image.width), String(image.height)];
  });
  const columns = luts.split(',').map((lut, column) => {
    const files = sources.map((_, i) => path.join(folder, `${i}.${column}`));
    execFileSync(render, [lut, '4', '3', ...sources.flatMap((source, i) => [...source, files[i]])]);
    return files.map((file) => { const data = fs.readFileSync(file); return { width: data.readInt32LE(0), height: data.readInt32LE(4), data: data.subarray(8) }; });
  });
  const heights = columns[0].map((image) => Math.round(WIDTH * image.height / image.width));
  const sheet = new PNG({ width: columns.length * (WIDTH + GAP) - GAP, height: heights.reduce((a, b) => a + b + GAP, -GAP) });
  sheet.data.fill(255);
  let top = 0;
  heights.forEach((height, row) => {
    columns.forEach((images, column) => {
      const image = images[row], scale = image.width / WIDTH;
      for (let y = 0; y < height; y++) for (let x = 0; x < WIDTH; x++) {
        const sum = [0, 0, 0]; let count = 0;
        const x0 = Math.floor(x * scale), y0 = Math.floor(y * scale);
        for (let j = y0; j < Math.min(image.height, Math.max(y0 + 1, Math.floor((y + 1) * scale))); j++)
          for (let i = x0; i < Math.min(image.width, Math.max(x0 + 1, Math.floor((x + 1) * scale))); i++, count++)
            for (let c = 0; c < 3; c++) sum[c] += image.data[(j * image.width + i) * 4 + c];
        const at = ((top + y) * sheet.width + column * (WIDTH + GAP) + x) * 4;
        for (let c = 0; c < 3; c++) sheet.data[at + c] = sum[c] / Math.max(1, count);
      }
    });
    top += height + GAP;
  });
  fs.writeFileSync(output, PNG.sync.write(sheet));
} finally {
  fs.rmSync(folder, { recursive: true });
}
