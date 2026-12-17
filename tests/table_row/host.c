#include <assert.h>
#include "program.h"

int main(void) {
	Table_Row state;
	table_row_init(&state);
	state.items.count = 4;
	state.items.active[1] = true;
	state.items.active[3] = true;

	assert(table_row(&state) == 0);
	assert(state.last_active == 3);
	assert(state.sum_rows == 6);   // (1 + 1) + (3 + 1)
	for (int row = 0; row < 4; row += 1) assert(state.items.value[row] == row);
	return 0;
}
