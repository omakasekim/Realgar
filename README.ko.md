# Realgar

베어메탈 x86_64 롱 모드 마이크로 커널 스터브 (Bare-Metal x86_64 Long Mode Micro-Kernel Stub)

외부 어셈블리 파일이나 NASM 툴체인 없이 100% 순수 Zig로 작성된 부팅 가능한 독립형 Multiboot/UEFI 마이크로 커널 하네스입니다.

[English Documentation](README.md)

## 아키텍처

- 순수 Zig 커널 엔트리: 네이키드 엔트리 포인트 `_start`가 외부 어셈블리 보일러플레이트 없이 머신 상태를 직접 초기화합니다.
- 4단계 페이징 (PML4): PML4, PDPT, Page Directory 구조 전반에 걸쳐 2MB 대형 페이지(huge page)를 사용하여 물리 메모리를 아이덴티티 매핑(identity mapping)합니다.
- 16550 UART 시리얼 콘솔: 115200 보드레이트(8N1) 및 FIFO 버퍼링으로 작동하는 직접 포트 I/O 드라이버(`0x3F8` COM1)를 내장했습니다.
- GDT 및 IDT 디스크립터: 완전한 64비트 세그먼트 디스크립터(커널 CS `0x08`, 커널 DS `0x10`) 및 256개 엔트리의 인터럽트 게이트 테이블을 설정합니다.
- 초소형 바이너리 풋프린트: multiboot1/multiboot2 헤더를 포함한 약 21 KB(ReleaseSmall)의 자립형 ELF64 이미지를 생성합니다. 아직 32비트에서 64비트로 전환하는 시작 코드가 없어 GRUB이나 QEMU `-kernel`로 바로 부팅할 수는 없습니다.

## 메모리 맵

```
0x0000_0000 - 0x000F_FFFF : 리얼 모드 및 BIOS 영역 (아이덴티티 매핑)
0x0010_0000 - 0x0010_4000 : Realgar 마이크로 커널 ELF (.multiboot, .text, .rodata)
0x0010_4000 - 0x0010_8000 : 정적 커널 스택 (16 KB 정렬)
0x0010_8000 - 0x0100_0000 : 16 MB 아이덴티티 매핑 물리 메모리 영역
```

## 빌드 및 테스트

```bash
# 호스트에서 단위 테스트 실행
zig build test

# 독립형 x86_64 마이크로 커널 ELF 컴파일
zig build -Doptimize=ReleaseSmall

# 4 GiB 비트맵에서 물리 프레임 할당기 벤치마크 (ReleaseFast)
zig build bench
```

## 0.3.0 변경 사항

- 프레임 비트맵 연산(`addFreeRegion`, `reserveRegion`, `allocContiguous`, `freeContiguous`)을 프레임 단위 비트 대신 64비트 워드 단위로 처리합니다. `allocContiguous`는 모두 사용 중인 앞부분을 다시 훑지 않도록 하한 표시(low-water mark)를 유지합니다. 결과는 이전과 같습니다.
- `zig build bench` 측정(Apple M 시리즈, ReleaseFast, 중앙값): `fromMemoryMap` 1818 us에서 28 us, 1 GiB 할당 후 `allocContiguous(512, 512)` 64회 99 us에서 12 us, `allocContiguous(16, 1)` 64회 31.5 us에서 0.4 us.
- `realgar inspect`는 이제 multiboot 헤더 전체가 하나의 PT_LOAD 세그먼트 파일 영역 안에 있어야 적재 가능으로 판정합니다. 이전에는 헤더의 첫 바이트만 확인했습니다.
- `zig build test`로 49개의 호스트 테스트를 실행합니다.

## 0.2.0 변경 사항

- 커널 이미지에 multiboot2 헤더를 추가했습니다 (메모리 맵, 커맨드 라인, 부트로더 이름, 기본 메모리 정보 요청 태그 포함).
- 범위 검사를 거치는 multiboot2 헤더 검증기와 부트 정보 파서 (`src/multiboot2.zig`).
- multiboot2 메모리 맵으로 초기화하는 비트맵 물리 프레임 할당기 (`src/pmm.zig`), 정렬된 연속 할당과 이중 해제 검출 지원.
- 4 KiB, 2 MiB, 1 GiB 페이지를 지원하는 4단계 페이지 테이블 매퍼 (`src/paging.zig`), 아이덴티티 및 상위 절반(higher-half) 커널 레이아웃 생성.
- `realgar inspect <image> [--json]` 명령과 `zig build inspect` 단계로 커널 ELF의 multiboot 헤더와 적재 주소를 확인합니다.
- `zig build test`로 46개의 호스트 테스트를 실행합니다.

## 라이선스

MIT License - Copyright (c) 2026 Jeong Hoon Kim
