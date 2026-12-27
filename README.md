# AmelieCam

영화 《아멜리에》 풍 룩을 프리뷰와 저장 사진에 적용하는 아이폰 카메라 앱.

- **윈도우에서 색 시험**: `GradeTester.html`을 크롬이나 엣지로 열고 사진(JPG/PNG)을 끌어다 놓기. 설치 불필요
- **아이폰에서 웹으로 촬영**: `WebCamera.html`을 HTTPS 주소에 올려 사파리로 열기 (`file://`이나 `http://`에서는 카메라가 켜지지 않음)
- **아이폰 앱**: Xcode 16 이상에서 `AmelieCam.xcodeproj` 열기 → Team 선택, Bundle Identifier 변경 → iOS 17 이상 실제 아이폰에서 실행
- **엔진**: `AmelieCam/film_engine.c` 하나를 앱과 시험 페이지가 함께 사용. 같은 입력 픽셀이면 압축 전 결과가 바이트 단위로 같음
- **룩**: 아멜리에, 아멜리에 2(빨강·초록 보색 대비 + 노란 공기), 중경삼림, 중경삼림 2(틸 앤 오렌지), 콜 미 바이 유어 네임, 라라랜드, 라라랜드 2(보라·노랑 대비) (`LUT/`). 시험 페이지와 아이폰 앱에서 골라 쓰기
- **화면 비율·화각**: 앱은 4:3과 16:9. 후면 카메라만 쓰고 화각은 35mm 렌즈에 맞춤
- **배경색**: 프리뷰에서 0.5초마다 색을 뽑아 천천히 바꿈. `Backdrop.swift`
- **색 조정**: `Tools/make_lut.py` 수정 → `python3 Tools/make_lut.py` → `python3 Tools/build_tester.py [zig 경로]`로 시험 페이지 갱신
- **버전 기록**: 앱에서 룩 이름 아래의 `v번호`를 누르면 변경 기록이 나오고, 지난 버전을 골라 그때의 색과 효과로 촬영 가능(v1~v9는 삭제, v10부터 기록). 추가 방법은 `LookVersion.swift` 참고
- **비네팅·필름 프린트·그레인 강도**: `film_engine.c`의 `VERSIONS`. 기존 줄은 두고 끝에 추가
- **블룸·할레이션 강도**: `film_engine.c`의 `final_rows`
