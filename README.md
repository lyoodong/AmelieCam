# AmelieCam

영화의 색을 프리뷰와 저장 사진에 적용하는 아이폰 카메라 앱. 영화마다 앱이 하나씩 따로 빌드된다.

| 스키마 | 앱 이름 | 번들 ID | 룩 |
|---|---|---|---|
| `BDNM-TNO` | BDNM T&O | `com.bdnm.tno` | 중경삼림 2 (청록·주황) |
| `BDNM-GNR` | BDNM G&R | `com.bdnm.gnr` | 아멜리에 2 (초록·빨강) |
| `BDNM-PNY` | BDNM P&Y | `com.bdnm.pny` | 라라랜드 2 (보라·노랑) |

- **윈도우에서 색 시험**: `GradeTester.html`을 크롬이나 엣지로 열고 사진(JPG/PNG)을 끌어다 놓기. 설치 불필요
- **아이폰에서 웹으로 촬영**: `WebCamera.html`을 HTTPS 주소에 올려 사파리로 열기 (`file://`이나 `http://`에서는 카메라가 켜지지 않음)
- **아이폰 앱**: Xcode 16 이상에서 `AmelieCam.xcodeproj` 열기 → 타깃마다 Team 선택 → 위쪽에서 스키마를 고르고 iOS 17 이상 실제 아이폰에서 실행
- **앱마다 다른 것**: LUT, 아이콘(`Assets.xcassets`의 `AppIcon-…`), 이름, 번들 ID. 어느 LUT를 쓸지는 `Film.swift`가 정함. 나머지 코드와 빌드 설정은 공통
- **엔진**: `AmelieCam/film_engine.c` 하나를 앱과 시험 페이지가 함께 사용. 같은 입력 픽셀이면 압축 전 결과가 바이트 단위로 같음
- **시험용 룩**: 앱이 쓰는 셋 말고도 아멜리에, 중경삼림, 콜 미 바이 유어 네임, 라라랜드가 `LUT/`에 있고 시험 페이지에서 고를 수 있음
- **화면 비율·화각**: 앱은 4:3과 16:9. 후면 카메라만 쓰고 화각은 35mm 렌즈에 맞춤
- **격자·찍은 사진**: 프리뷰 아래 버튼으로 3등분 격자를 켜고 끔. 왼쪽 아래 사진을 누르면 앱으로 찍은 사진을 볼 수 있음. 앱에는 긴 변 2048픽셀 사본만 두고 원본은 사진 앱에 저장
- **배경색**: 프리뷰에서 0.5초마다 색을 뽑아 천천히 바꾸고, 그 위에 종이 무늬(`Assets.xcassets/Paper`, `Tools/make_paper.py`로 생성)를 얹음. `Backdrop.swift`
- **색 조정**: `Tools/make_lut.py` 수정 → `python3 Tools/make_lut.py` → `python3 Tools/build_tester.py [zig 경로]`로 시험 페이지 갱신
- **비네팅·필름 프린트·그레인 강도**: `film_engine.c`의 `VERSIONS`. 앱은 마지막 줄을 사용
- **블룸·할레이션 강도**: `film_engine.c`의 `final_rows`
