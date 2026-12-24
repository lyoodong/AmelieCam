# AmelieCam

영화 《아멜리에》 풍 룩을 프리뷰와 저장 사진에 똑같이 적용하는 아이폰 카메라 앱.

- 필요: Xcode 16 이상, iOS 17 이상 **실제 아이폰** (시뮬레이터에는 카메라 없음)
- 실행: `AmelieCam.xcodeproj` 열기 → Signing & Capabilities에서 Team 선택, Bundle Identifier를 고유한 값으로 변경 → 실행
- 색 조정: `Tools/make_lut.py` 수정 후 `python3 Tools/make_lut.py LUT/Amelie.cube preview.png`
- LUT 교체: sRGB/Rec.709 입출력용 `.cube`(최대 64³)로 `LUT/Amelie.cube`를 덮어쓰기
- 그레인·블룸·할레이션 강도: `AmelieCam/FilmGradeProcessor.swift`
- 그레이딩 시험(맥): `bash Tools/grade.sh 사진.heic` → 앱과 같은 소스로 처리한 `사진_amelie.heic` 생성, 4:3 전체는 `--full`
