#include <assert.h>
#include "program.h"

static int nudge_calls;
void nudge(Nodes_Table *nodes) { nudge_calls += 1; nodes->heat[0] += 10; }

int main(void) {
	Chain state;
	chain_init(&state);
	state.nodes.count = state.links.count = 3;
	for (int row = 0; row < 3; row += 1) {   // a ring: 0 to 1 to 2 to 0
		state.nodes.heat[row] = row == 0;
		state.links.from[row] = row;
		state.links.to[row] = (row + 1) % 3;
	}
	assert(chain(&state) == 0);
	// pass 1 leaves heat at {2, 1, 1} and pass 2 at {6, 3, 4}
	assert(state.nodes.heat[1] == 0.0f);    // stops at 0, its gate fails in pass 4
	assert(state.nodes.heat[2] == 0.0f);    // and row 2 still runs pass 4
	assert(nudge_calls == 4);               // a whole-table proc runs once per pass
	assert(state.nodes.heat[0] == 42.0f);
	return 0;
}
