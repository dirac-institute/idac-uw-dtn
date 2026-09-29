// Validates the VOMS attributes in a proxy exactly the way libXrdVoms does
// (XrdVomsFun::VOMSFun): a default vomsdata, i.e. VERIFY_FULL, then
// Retrieve(RECURSE_CHAIN). Honors X509_VOMS_DIR and X509_CERT_DIR.
//
// voms-proxy-info is no substitute: when verification fails it silently falls
// back to VERIFY_NONE and prints the attributes anyway.
#include <voms/voms_api.h>
#include <openssl/pem.h>
#include <cstdio>
#include <iostream>

int main(int argc, char **argv) {
  if (argc != 2) { std::cerr << "usage: xrdvoms-check proxy.pem\n"; return 2; }
  FILE *f = fopen(argv[1], "r");
  if (!f) { perror(argv[1]); return 2; }
  // First certificate is the proxy, the rest its chain; PEM_read_X509 skips
  // the proxy's private key block.
  X509 *pxy = PEM_read_X509(f, NULL, NULL, NULL);
  STACK_OF(X509) *stk = sk_X509_new_null();
  while (X509 *x = PEM_read_X509(f, NULL, NULL, NULL)) sk_X509_push(stk, x);
  fclose(f);

  vomsdata v;
  if (!v.Retrieve(pxy, stk, RECURSE_CHAIN)) {
    std::cout << "retrieval FAILED: " << v.ErrorMessage() << "\n";
    return 1;
  }
  for (auto &d : v.data)
    for (auto &q : d.fqan) std::cout << d.voname << " " << q << "\n";
  return 0;
}
