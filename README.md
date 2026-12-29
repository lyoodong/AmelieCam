# AmelieCam

찍은 사진에 영화의 색을 입히는 아이폰 카메라 앱. 프리뷰는 필터 없이 카메라 그대로 보여 준다. 영화마다 앱이 하나씩 따로 빌드된다.

| 스키마 | 앱 이름 | 번들 ID | 룩 |
|---|---|---|---|
| `BDNM-TNO` | BDNM T&O | `com.bdnm.tno` | 중경삼림 1~3 (청록·주황) |
| `BDNM-GNR` | BDNM G&R | `com.bdnm.gnr` | 아멜리에 1~6 (초록·빨강) |
| `BDNM-PNY` | BDNM P&Y | `com.bdnm.pny` | 라라랜드 1~3 (보라·노랑) |

- **화면 와이어프레임**: `Wireframe.html`을 브라우저로 열기
- **목업 프레임**: `MockupFrame.html`. 앱의 촬영 화면과 같은 치수·동작으로 찍어 보고 결과를 볼 수 있음
- **아이폰 앱**: Xcode 16 이상에서 `AmelieCam.xcodeproj` 열기 → 타깃마다 Team 선택 → 위쪽에서 스키마를 고르고 iOS 17 이상 실제 아이폰에서 실행
- **앱마다 다른 것**: LUT, 아이콘(`Assets.xcassets`의 `AppIcon-…`), 이름, 번들 ID. 어느 LUT를 쓸지는 `Film.swift`가 정하고, 파일은 타깃의 Copy Bundle Resources에도 넣어야 함. 나머지 코드와 빌드 설정은 공통
- **엔진**: `AmelieCam/film_engine.c`가 촬영한 사진에 룩을 입힘. PC 검사 도구도 같은 파일을 사용
- **필름 버전**: 오른쪽의 임시 버튼(V6 등)을 눌러 고름. 마지막 선택을 기억하고, 새 버전이 추가되면 새 버전부터 보여 줌
- **앱이 없는 룩**: 콜 미 바이 유어 네임은 `LUT/`에 파일만 있음
- **화면비·화각**: 1.43:1과 2.39:1을 스위치로 바꿈. 저장하는 사진도 같은 비율. 후면 카메라만 쓰고 화각은 35mm 렌즈에 맞춤
- **촬영 정보**: 뷰파인더 위에 도시 이름과 배터리, 아래에 ISO·조리개·셔터 속도. 0.5초마다 새로 읽음. 위치는 화면에만 쓰고 사진에는 저장하지 않으며, 권한이 없으면 비워 둠. `ShotInfo.swift`
- **화면 방향**: 앱은 세로 고정. 촬영 화면만 90도 돌려 가로로 그림(다이내믹 아일랜드가 왼쪽). 배치 계산은 `CameraLayout.swift`. 찍은 사진 화면은 세로
- **저장 방향**: 어느 방향으로 들고 찍든 뷰파인더에 보이는 그대로 가로로 저장
- **처리 중 표시**: 셔터를 누르면 찍은 사진 버튼 둘레에 상징색 띠가 돌고, 처리가 끝나면 돌던 바퀴만 마저 돌고 멈춤. `CameraScreen.swift`의 `DevelopingRing`
- **격자·찍은 사진**: 화면비 스위치 아래 버튼으로 3등분 격자를 켜고 끔. 그 옆의 사진 버튼을 누르면 앱으로 찍은 사진을 볼 수 있음. 앱에는 긴 변 2048픽셀 사본만 두고 원본은 사진 앱에 저장
- **배경색**: 프리뷰에서 0.5초마다 색을 뽑아 천천히 바꿈. 프리뷰 위아래 여백에도 보임. `Backdrop.swift`
- **색 조정**: `Tools/make_lut.py` 수정 → `python3 Tools/make_lut.py`
- **배경 흐림**: 사진 한 장에서 거리를 추정해 초점 밖을 렌즈처럼 흐림. 초점은 눌러서 맞춘 곳, 없으면 얼굴(여럿이면 모두), 얼굴도 없으면 한가운데. 초점이 놓인 물체는 Vision의 피사체 분리로 따내 통째로 선명하게 둠. 거리는 `DepthAnythingV2SmallF16P8.mlpackage`(Depth Anything V2 Small, Apache 2.0, 약 25MB), 흐림은 `lens_blur.c`, 연결은 `LensBlur.swift`
- **RAW**: 아이폰의 샤프닝을 피하려고 RAW로 찍어 직접 현상함. RAW는 카메라 줌과 함께 쓸 수 없어 35mm 화각은 받은 이미지를 잘라서 맞추고, 저장하는 사진은 약 600만 화소
- **질감 비교(임시)**: 버전 버튼의 창에서 배경 흐림과 RAW를 따로 켜고 끔
- **비네팅·필름 프린트·그레인 강도**: `film_engine.c`의 `VERSIONS`. 앱은 마지막 줄을 사용
- **블룸·할레이션 강도**: `film_engine.c`의 `final_rows`
- **셔터음**: 내지 않음. `CaptureService.swift`
- **TestFlight 자동 업로드**: 앱에 들어가는 파일을 바꿔 `main`에 푸시하면 GitHub가 앱 3개를 빌드해 올림(`.github/workflows/testflight.yml`). 빌드 번호는 자동으로 올라감. 저장소 Secrets에 `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`(키 파일 내용 전체)이 필요하고, 없으면 빌드만 확인함
- **검사 도구**: `Tools/check/`. 실행 방법은 `CLAUDE.md`의 테스트 절차, 결정 과정은 `BACKGROUND_HISTORY.md` 참고
