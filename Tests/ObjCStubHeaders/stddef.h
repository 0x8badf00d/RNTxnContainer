#ifndef KIOSK_STUB_STDDEF_H
#define KIOSK_STUB_STDDEF_H

typedef __SIZE_TYPE__ size_t;
typedef __PTRDIFF_TYPE__ ptrdiff_t;

#ifndef NULL
#ifdef __cplusplus
#define NULL nullptr
#else
#define NULL ((void *)0)
#endif
#endif

#endif /* KIOSK_STUB_STDDEF_H */
