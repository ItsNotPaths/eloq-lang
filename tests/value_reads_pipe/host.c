#include <assert.h>
#include "program.h"

int main(void) {
	Value_Reads_Pipe state;
	value_reads_pipe_init(&state);
	assert(value_reads_pipe(&state) == 0);
	assert(state.report == 10.0f);
	state.offset = (Vector3){{1, 0, 0}};
	assert(value_reads_pipe(&state) == 0);
	assert(state.report == 0.0f);
	return 0;
}
