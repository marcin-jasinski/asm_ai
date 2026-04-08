NASM       = nasm
NASM_FLAGS = -f elf64 -g -F dwarf -I src/
LD         = ld
LD_FLAGS   =

SRC_DIR    = src
BUILD_DIR  = build
TARGET     = $(BUILD_DIR)/agent

SOURCES    = $(wildcard $(SRC_DIR)/*.asm)
OBJECTS    = $(patsubst $(SRC_DIR)/%.asm, $(BUILD_DIR)/%.o, $(SOURCES))

.PHONY: all clean test

all: $(TARGET)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.asm $(SRC_DIR)/*.inc | $(BUILD_DIR)
	$(NASM) $(NASM_FLAGS) $< -o $@

$(TARGET): $(OBJECTS)
	$(LD) $(LD_FLAGS) -o $@ $^

clean:
	git clean -fdX

test: all
	@bash tests/run_tests.sh
