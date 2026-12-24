# Realgar

베어메탈 x86_64 롱 모드 마이크로 커널 스터브 (Bare-Metal x86_64 Long Mode Micro-Kernel Stub)

외부 어셈블리 파일이나 NASM 툴체인 없이 100% 순수 Zig로 작성된 독립형 Multiboot2 마이크로 커널 하네스입니다. multiboot2 로더가 32비트 보호 모드로 진입시키면 롱 모드로 전환하고, 예외 처리기를 설치하고, 메모리 맵을 읽어 프레임 할당기와 자체 페이지 테이블을 만들어 적재한 뒤 정지합니다. UEFI는 직접 지원하지 않습니다.

[English Documentation](README.md)

## 아키텍처

- 순수 Zig 커널 엔트리: `_start`(`src/boot.zig`, Zig 소스 안의 인라인 어셈블리)가 롱 모드 지원을 확인하고, 처음 4 GiB를 2 MiB 페이지로 매핑하고, 64비트 모드로 전환한 뒤 32 KiB 스택에서 Zig 코드를 호출합니다.
- 4단계 페이징 (PML4): 커널이 자체 테이블을 만들어 적재합니다. 처음 1 GiB를 아이덴티티 매핑하고 `0xFFFF_FFFF_8000_0000`에도 매핑합니다.
- 16550 UART 시리얼 콘솔: 115200 보드레이트(8N1) 및 FIFO 버퍼링으로 작동하는 직접 포트 I/O 드라이버(`0x3F8` COM1)를 내장했습니다.
- GDT, IDT 및 예외 처리(`src/trap.zig`): 커널 CS `0x08`, 커널 DS `0x10`과 CPU 예외 32개의 처리기를 설정합니다. 예외가 발생하면 이름, 오류 코드, RIP, RSP, RFLAGS(페이지 폴트는 CR2도)를 출력하고 정지합니다. 하드웨어 인터럽트는 사용하지 않습니다.
- 초소형 바이너리 풋프린트: multiboot1/multiboot2 헤더를 포함한 약 21 KB(ReleaseSmall)의 자립형 ELF64 이미지를 생성합니다.

## 메모리 맵

```
0x0000_0000 - 0x000F_FFFF : 리얼 모드 및 BIOS 영역 (프레임 할당기가 내주지 않음)
0x0010_0000 - 0x0010_003C : .multiboot (multiboot2 헤더 0x100000, multiboot1 헤더 0x100030)
0x0010_1000 - 0x0010_2E89 : .text (진입점 0x102b50)
0x0010_3000 - 0x0010_3908 : .rodata
0x0010_4000 - 0x0013_E000 : .bss (스택, 부팅용 페이지 테이블, GDT, IDT, 128 KiB 프레임 비트맵, 테이블 8개짜리 페이지 테이블 풀)
```

## 부팅

x86용 multiboot2 로더(예: GRUB의 `multiboot2 /boot/realgar.elf`)로 시작할 수 있도록 만들었습니다. QEMU의 `-kernel` 옵션은 64비트 ELF를 거부하므로 사용할 수 없습니다.

`scripts/boot_test.py`는 링크된 이미지를 에뮬레이션된 CPU(Unicorn)에서 multiboot2 로더가 넘겨주는 상태로 시작하고, 무작위 메모리 맵과 모듈에 대해 시리얼 출력과 빈 프레임 수를 자체 계산과 비교합니다. 실제 하드웨어나 GRUB에서는 아직 실행해 보지 않았습니다.

```bash
python3 -m pip install unicorn
python3 scripts/boot_test.py zig-out/bin/realgar.elf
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

## 미출시 변경 사항

- 32비트에서 64비트로 전환하는 시작 코드, 자체 스택, 예외 처리기를 추가하고, 직접 만든 페이지 테이블을 적재합니다.
- 부트 모듈을 읽어 출력하고 해당 메모리를 할당 대상에서 제외합니다. 이전에는 모듈이 있는 메모리를 할당할 수 있었습니다.
- `realgar inspect`가 ELF32 커널을 지원하고, 다른 CPU용 이미지나 적재 주소를 알 수 없는 이미지를 부팅 가능으로 판정하지 않으며, 그 이유를 출력합니다.
- `zig build test`로 54개의 호스트 테스트를 실행합니다.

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
