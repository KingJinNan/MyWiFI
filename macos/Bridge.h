#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPM.h>

static inline uint32_t mywifi_clamshell_message(void) {
    return kIOPMMessageClamshellStateChange;
}

char *mywifi_request(const char *request);
void mywifi_free(char *reply);
