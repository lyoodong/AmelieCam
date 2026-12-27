// 룩 비교에 쓰는 시험 사진을 홈 폴더의 ameliecam-photos에 받는다. 이미 있는 사진은 건너뛴다.
// 사용법: node Tools/check/photos.js
// 모두 공개 라이선스 사진이지만 남의 사진이므로 저장소에는 넣지 않고 출처만 적는다.
const fs = require('fs'), os = require('os'), path = require('path');
const folder = path.join(os.homedir(), 'ameliecam-photos');
const flickr = 'https://live.staticflickr.com/', commons = 'https://thumb.wikimedia.org/wikipedia/commons/thumb/';
// [이름, 주소, 저작자, 라이선스, 출처]
const photos = [
  ['beach', `${flickr}7531/15509830424_36108a49b5_b.jpg`, 'Leshaines123', 'CC BY 2.0', 'https://www.flickr.com/photos/46018453@N06/15509830424'],
  ['cafe', `${flickr}7436/13025542604_aff4d883ed_b.jpg`, 'Global X', 'CC BY 2.0', 'https://www.flickr.com/photos/25601791@N00/13025542604'],
  ['food', `${flickr}3740/13748611834_3a4f5f91a1_b.jpg`, 'bryan...', 'CC BY-SA 2.0', 'https://www.flickr.com/photos/91049143@N00/13748611834'],
  ['friends1', `${flickr}6101/6216460488_8cc24d3437.jpg`, 'dpstyles™', 'CC BY 2.0', 'https://www.flickr.com/photos/77725780@N00/6216460488'],
  ['friends2', `${flickr}7343/9450532584_bd856a2b0d_b.jpg`, 'City Foodsters', 'CC BY 2.0', 'https://www.flickr.com/photos/89060048@N03/9450532584'],
  ['mcdonalds', `${flickr}6111/6368223683_13e07ab5b2_b.jpg`, 'MIKI Yoshihito', 'CC BY 2.0', 'https://www.flickr.com/photos/7940758@N07/6368223683'],
  ['park', `${flickr}6036/6303858089_3524503673_b.jpg`, 'Paul from www.Castaways.com.au', 'CC BY 2.0', 'https://www.flickr.com/photos/54113234@N05/6303858089'],
  ['pool', `${flickr}4018/5157969146_bc5ab0926b_b.jpg`, 'mynameisharsha', 'CC BY-SA 2.0', 'https://www.flickr.com/photos/27526538@N07/5157969146'],
  ['room', `${flickr}3785/9845370615_73ce3a5788_b.jpg`, 'Sharon Hahn Darlin', 'CC BY 2.0', 'https://www.flickr.com/photos/41980486@N07/9845370615'],
  ['street', `${flickr}7088/7384249914_18599c6575_b.jpg`, 'Ү', 'CC BY 2.0', 'https://www.flickr.com/photos/7811493@N07/7384249914'],
  ['neon1', `${commons}0/01/Hong_Kong_night_street_2.jpg/960px-Hong_Kong_night_street_2.jpg`, 'Wilfredo Rodríguez', 'CC0', 'https://commons.wikimedia.org/wiki/File:Hong_Kong_night_street_2.jpg'],
  ['neon2', `${commons}2/29/Hong_Kong_in_the_night.jpg/960px-Hong_Kong_in_the_night.jpg`, 'Wilfredo Rodríguez', 'CC0', 'https://commons.wikimedia.org/wiki/File:Hong_Kong_in_the_night.jpg'],
  ['window', `${commons}9/90/Window_in_a_cafe_in_San_Gimignano_%2802182%292.jpg/960px-Window_in_a_cafe_in_San_Gimignano_%2802182%292.jpg`, 'Rhododendrites', 'CC BY-SA 4.0', 'https://commons.wikimedia.org/wiki/File:Window_in_a_cafe_in_San_Gimignano_(02182)2.jpg'],
];

(async () => {
  fs.mkdirSync(folder, { recursive: true });
  let failed = 0;
  for (const [name, url, , , page] of photos) {
    const file = path.join(folder, `${name}.jpg`);
    if (fs.existsSync(file)) { console.log('있음', file); continue; }
    try {
      const response = await fetch(url, { headers: { 'User-Agent': 'photo-color-test/1.0' }, signal: AbortSignal.timeout(20000) });
      const data = Buffer.from(await response.arrayBuffer());
      if (!response.ok || data[0] !== 0xff || data[1] !== 0xd8) throw new Error(`응답 ${response.status}`);
      fs.writeFileSync(file, data);
      console.log('받음', file);
    } catch (error) { failed++; console.log('실패', name, error.message, page); }
  }
  process.exitCode = failed ? 1 : 0;
})();
