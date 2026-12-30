# BDNM GR

아이폰의 RAW를 리코 GR처럼 현상하는 카메라 앱. AmelieCam(필름 색 카메라)과는 코드를 나누지 않는 별개의 프로젝트다.

- 번들 ID `com.bdnm.gnr`, 버전 2.0. 앱스토어 커넥트의 BDNM G&R 자리를 쓴다.
- iOS 17 이상, 뒷면 기본 카메라, 3:2 비율, 28mm(GR III)와 40mm(GR IIIx) 화각

## 사진이 만들어지는 순서

1. **RAW 풀기** `LinearPhoto.swift`: 아이폰의 톤 보정, 윤곽 강조, 어두운 곳 밝히기를 모두 끄고 빛의 양 그대로 편다. RAW에 적힌 기준 노출로 GR과 밝기를 맞춘다.
2. **배경 흐림** `LensBlur.swift`, `lens_blur.c`: Depth Anything V2로 거리를 추정해 초점 밖을 흐린다. 세기는 35mm f/1.0과 같게 고정했다(`PhotoDeveloper.swift`의 `blurStrength` 1). 실제 GR IIIx(f/2.8)는 0.3쯤이다.
3. **HDF** `gr_engine.c`: 색을 입히기 전, 빛의 단계에서 일부를 둘레로 번지게 한다.
4. **색, 선명도, 입자** `gr_engine.c`, `gr_curve.h`: GR의 밝기 곡선을 채널마다 똑같이 입히고 가는 디테일을 살린 뒤, 색 없이 밝기만 흔드는 입자를 더한다.
5. 든 방향대로 세워 sRGB HEIC로 저장한다.

## 값의 근거

- **색**: GR III의 DNG에는 센서 값과 카메라 JPEG이 함께 있다. 둘을 견주니 기본 색(스탠다드)은 색을 섞지 않고 채널마다 같은 S자 곡선만 입힌 것이었다. 곡선만으로 카메라 JPEG과 평균 0.83/255 차이다. 잰 사진은 하늘, 바다, 풀이라 빨강과 피부색은 직접 견주지 못했다.
- **HDF**: 켜고 끄고 찍은 사진 두 쌍에서 무늬의 굵기마다 대비가 줄어든 비율을 쟀다. 엔진은 모든 굵기에서 0.05 안으로 맞는다.
- **밝은 빛의 번짐**: 센서가 가득 찬 빛은 실제로 더 밝았다고 보고 번질 때만 2.5배로 친다. 재지 못하고 정한 값이다.

곡선은 `python3 Tools/make_curve.py GR3.DNG GR3x.DNG`로 다시 만든다. 쓴 파일(CC0)의 주소는 스크립트 안에 있다.

## 화면

세로 고정이고 촬영 화면만 가로다. 화각 스위치, 격자, 찍은 사진, HDF 버튼, 입자 슬라이더(0~100%, 처음에는 30%), 셔터가 있다. 촬영 화면에는 색만 입히고 HDF, 입자, 배경 흐림은 찍은 사진에만 입힌다.

촬영 화면은 RAW가 아니라 아이폰이 이미 처리한 영상이라 사진과 똑같이 만들 수는 없다. `ViewTone.swift`가 채도를 67%로 낮추고 같은 곡선을 입히며, 밝기는 찍을 때마다 저장한 사진에 맞춰 간다. 채도는 같은 장면을 아이폰 15 프로와 GR IIIx로 찍은 두 쌍에서 쟀다.

## 검사

| 바꾼 것 | 실행할 것 |
|---|---|
| Swift, Xcode 프로젝트 | `cd Tools/check && npm install --no-package-lock` 후 `node --liftoff-only Tools/check/check.js` |
| C 엔진 | `python3 Tools/check/engine.py` (gcc 필요, 20초) |

## 라이선스

거리 추정 모델은 Depth Anything V2 Small(Apache 2.0)이다. 리코의 코드, 프로파일, 로고는 쓰지 않는다.
