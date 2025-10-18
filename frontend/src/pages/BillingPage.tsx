import { useEffect, useMemo, useState } from "react";
import { MainLayout } from "../components/layout";
import { Card, Button, Input, Modal, Badge } from "../components/common";
import { DollarSign, FileText, CreditCard } from "lucide-react";
import { billingService, bookingService } from "../services";
import serviceService from "../services/serviceService";
import type {
  Invoice,
  Payment,
  PaymentMethod,
  Booking,
  ServiceUsage,
} from "../types";
import { toast } from "react-toastify";
import { format } from "date-fns";
import { useLocation } from "react-router-dom";

// Helpers to coerce/format numbers (ADD)
const toNumber = (v: any) =>
  v == null ? 0 : typeof v === "number" ? v : Number(v);
const fmt = (v: any) =>
  toNumber(v).toLocaleString(undefined, {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });

const BillingPage = () => {
  const [bookingSearch, setBookingSearch] = useState("");
  const [invoice, setInvoice] = useState<Invoice | null>(null);
  const [booking, setBooking] = useState<Booking | null>(null);
  const [payments, setPayments] = useState<Payment[]>([]);
  const [usages, setUsages] = useState<ServiceUsage[]>([]);
  const [loading, setLoading] = useState(false);
  const [showPaymentModal, setShowPaymentModal] = useState(false);
  const location = useLocation();
  const bookingIdFromQuery = useMemo(() => {
    const params = new URLSearchParams(location.search);
    const id = params.get("bookingId");
    return id ? Number(id) : undefined;
  }, [location.search]);

  const [paymentData, setPaymentData] = useState<{
    invoiceID: number;
    paymentMethod: PaymentMethod;
    amount: string;
  }>({
    invoiceID: 0,
    paymentMethod: "Cash",
    amount: "",
  });

  const handleSearchInvoice = async (overrideId?: number | string) => {
    const idToSearch = overrideId ?? bookingSearch;
    if (!idToSearch) {
      toast.warning("Please enter a booking ID");
      return;
    }

    try {
      setLoading(true);

      // Get booking to verify and use for room breakdown
      const bk = await bookingService.getBookingById(Number(idToSearch));
      setBooking(bk);

      if (
        bk.bookingStatus !== "CheckedOut" &&
        bk.bookingStatus !== "CheckedIn"
      ) {
        toast.warning(
          "Invoice can only be generated for checked-in or checked-out bookings"
        );
        return;
      }

      // Try to get existing invoice or generate new one
      try {
        const invoiceData = await billingService.getInvoiceByBooking(
          Number(idToSearch)
        );
        setInvoice(invoiceData);

        // Get payments
        const paymentsData = await billingService.getPaymentsByInvoice(
          invoiceData.invoiceID
        );
        setPayments(paymentsData);

        // Get service usages for breakdown
        const svcUsages = await serviceService.getServicesByBooking(
          Number(idToSearch)
        );
        setUsages(svcUsages);
      } catch (error: any) {
        if (error.response?.status === 404) {
          // Generate invoice if it doesn't exist
          await billingService.generateInvoice(Number(idToSearch));
          const invoiceData = await billingService.getInvoiceByBooking(
            Number(idToSearch)
          );
          setInvoice(invoiceData);
          setPayments([]);
          const svcUsages = await serviceService.getServicesByBooking(
            Number(idToSearch)
          );
          setUsages(svcUsages);
          toast.success("Invoice generated successfully");
        } else {
          throw error;
        }
      }
    } catch (error: any) {
      toast.error(error.response?.data?.detail || "Failed to fetch invoice");
      setInvoice(null);
      setPayments([]);
    } finally {
      setLoading(false);
    }
  };

  // If a bookingId is provided in the query string, auto load the invoice
  useEffect(() => {
    if (bookingIdFromQuery) {
      const idStr = String(bookingIdFromQuery);
      if (bookingSearch !== idStr) setBookingSearch(idStr);
      // Trigger load when query changes
      (async () => {
        await handleSearchInvoice(bookingIdFromQuery);
      })();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [bookingIdFromQuery]);

  const handleProcessPayment = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!invoice) {
      toast.error("No invoice selected");
      return;
    }

    const amount = parseFloat(paymentData.amount);
    if (isNaN(amount) || amount <= 0) {
      toast.error("Please enter a valid amount");
      return;
    }

    if (amount > (invoice.balanceDue || 0)) {
      toast.error("Payment amount cannot exceed balance due");
      return;
    }

    try {
      await billingService.processPayment({
        invoiceID: invoice.invoiceID,
        paymentMethod: paymentData.paymentMethod,
        amount: amount,
      });

      toast.success("Payment processed successfully");
      setShowPaymentModal(false);
      setPaymentData({ invoiceID: 0, paymentMethod: "Cash", amount: "" });

      // Refresh invoice
      handleSearchInvoice();
    } catch (error: any) {
      toast.error(error.response?.data?.detail || "Payment failed");
    }
  };

  const getStatusBadge = (status: string) => {
    const variants: Record<string, "success" | "warning" | "danger" | "info"> =
      {
        Paid: "success",
        "Partially Paid": "warning",
        Pending: "info",
        Cancelled: "danger",
      };
    return <Badge variant={variants[status] || "info"}>{status}</Badge>;
  };

  const nights = useMemo(() => {
    if (!booking) return 0;
    if (booking.nights && booking.nights > 0) return booking.nights;
    const inDt = new Date(booking.checkInDate).getTime();
    const outDt = new Date(booking.checkOutDate).getTime();
    const diffDays = Math.max(
      1,
      Math.round((outDt - inDt) / (1000 * 60 * 60 * 24))
    );
    return diffDays;
  }, [booking]);

  // FIX: coerce to numbers to avoid string concatenation
  const subtotal = useMemo(() => {
    if (!invoice) return 0;
    return toNumber(invoice.roomCharges) + toNumber(invoice.serviceCharges);
  }, [invoice]);

  // FIX: compute using numbers; guard against zero subtotal
  const taxRatePct = useMemo(() => {
    if (!invoice) return 0;
    const st = toNumber(subtotal);
    if (st <= 0) return 0;
    return (toNumber(invoice.taxAmount) / st) * 100;
  }, [invoice, subtotal]);

  // Derive total if API doesn’t provide invoice.totalAmount
  const derivedTotal = useMemo(() => {
    if (!invoice) return 0;
    return (
      toNumber(invoice.roomCharges) +
      toNumber(invoice.serviceCharges) +
      toNumber(invoice.taxAmount) -
      toNumber(invoice.discountAmount)
    );
  }, [invoice]);

  const balanceDueCalc = useMemo(() => {
    if (!invoice) return 0;
    const total = toNumber(invoice.totalAmount ?? derivedTotal);
    const paid = toNumber(invoice.settledAmount);
    return Math.max(0, total - paid);
  }, [invoice, derivedTotal]);

  return (
    <MainLayout>
      <div className="space-y-6">
        {/* Header */}
        <div>
          <h1 className="text-3xl font-bold text-gray-900">Billing</h1>
          <p className="text-gray-600 mt-1">
            Process payments and manage invoices
          </p>
        </div>

        {/* Search */}
        <Card>
          <div className="flex gap-4">
            <div className="flex-1">
              <Input
                type="number"
                placeholder="Enter Booking ID to view/generate invoice"
                value={bookingSearch}
                onChange={(e) => setBookingSearch(e.target.value)}
                onKeyPress={(e) => e.key === "Enter" && handleSearchInvoice()}
              />
            </div>
            <Button
              variant="primary"
              onClick={() => handleSearchInvoice()}
              loading={loading}
            >
              Search
            </Button>
          </div>
        </Card>

        {/* Invoice Details */}
        {invoice && (
          <div className="grid grid-cols-1 lg:grid-cols-3 gap-6">
            {/* Invoice Summary */}
            <Card className="lg:col-span-2">
              <div className="flex justify-between items-start mb-6">
                <div>
                  <h2 className="text-2xl font-bold text-gray-900">
                    Invoice #{invoice.invoiceID}
                  </h2>
                  <p className="text-gray-600">Booking #{invoice.bookingID}</p>
                </div>
                {getStatusBadge(invoice.invoiceStatus)}
              </div>

              <div className="space-y-6">
                {/* Room Charges Breakdown */}
                <div>
                  <h4 className="text-lg font-semibold mb-2">Room Charges</h4>
                  <div className="overflow-x-auto">
                    <table className="min-w-full text-sm border">
                      <thead className="bg-gray-50">
                        <tr>
                          <th className="px-3 py-2 text-left">Room Type</th>
                          <th className="px-3 py-2 text-right">Nights</th>
                          <th className="px-3 py-2 text-right">
                            Price/Night (LKR)
                          </th>
                          <th className="px-3 py-2 text-right">Total (LKR)</th>
                        </tr>
                      </thead>
                      <tbody>
                        <tr>
                          <td className="px-3 py-2">
                            {booking?.typeName ?? "-"}
                          </td>
                          <td className="px-3 py-2 text-right">{nights}</td>
                          <td className="px-3 py-2 text-right">
                            {fmt(booking?.rate)}
                          </td>
                          <td className="px-3 py-2 text-right">
                            {fmt(invoice.roomCharges)}
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>

                {/* Service Charges Breakdown */}
                <div>
                  <h4 className="text-lg font-semibold mb-2">
                    Service Charges
                  </h4>
                  {usages.length === 0 ? (
                    <p className="text-sm text-gray-500">No services used</p>
                  ) : (
                    <div className="overflow-x-auto">
                      <table className="min-w-full text-sm border">
                        <thead className="bg-gray-50">
                          <tr>
                            <th className="px-3 py-2 text-left">Service</th>
                            <th className="px-3 py-2 text-right">Quantity</th>
                            <th className="px-3 py-2 text-right">
                              Price/Unit (LKR)
                            </th>
                            <th className="px-3 py-2 text-right">
                              Total (LKR)
                            </th>
                          </tr>
                        </thead>
                        <tbody>
                          {usages.map((u) => {
                            const qty = toNumber(u.quantity);
                            const rate = toNumber(u.rate);
                            const total = toNumber(u.totalCharge ?? rate * qty);
                            return (
                              <tr key={u.usageID}>
                                <td className="px-3 py-2">{u.serviceType}</td>
                                <td className="px-3 py-2 text-right">{qty}</td>
                                <td className="px-3 py-2 text-right">
                                  {fmt(rate)}
                                </td>
                                <td className="px-3 py-2 text-right">
                                  {fmt(total)}
                                </td>
                              </tr>
                            );
                          })}
                        </tbody>
                      </table>
                    </div>
                  )}
                </div>

                {/* Totals */}
                <div className="space-y-2">
                  <div className="flex justify-between py-2 border-b">
                    <span className="text-gray-600">Subtotal:</span>
                    <span className="font-medium">LKR {fmt(subtotal)}</span>
                  </div>
                  <div className="flex justify-between py-2 border-b">
                    <span className="text-gray-600">
                      Tax ({fmt(taxRatePct)}%):
                    </span>
                    <span className="font-medium">
                      LKR {fmt(invoice.taxAmount)}
                    </span>
                  </div>
                  {toNumber(invoice.discountAmount) > 0 && (
                    <div className="flex justify-between py-2 border-b text-green-600">
                      <span>Discount:</span>
                      <span className="font-medium">
                        - LKR {fmt(invoice.discountAmount)}
                      </span>
                    </div>
                  )}
                  <div className="flex justify-between py-3 border-t-2 border-gray-800">
                    <span className="text-lg font-bold">Total Amount:</span>
                    <span className="text-lg font-bold">
                      LKR {fmt(invoice.totalAmount ?? derivedTotal)}
                    </span>
                  </div>
                  <div className="flex justify-between py-2 bg-blue-50 px-3 rounded">
                    <span className="text-blue-900">Amount Paid:</span>
                    <span className="font-medium text-blue-900">
                      LKR {fmt(invoice.settledAmount)}
                    </span>
                  </div>
                  <div className="flex justify-between py-2 bg-red-50 px-3 rounded">
                    <span className="text-red-900 font-medium">
                      Remaining Balance:
                    </span>
                    <span className="font-bold text-red-900">
                      LKR {fmt(invoice.balanceDue ?? balanceDueCalc)}
                    </span>
                  </div>
                </div>

                {/* Action Button */}
                {invoice.invoiceStatus !== "Paid" &&
                  invoice.invoiceStatus !== "Cancelled" && (
                    <Button
                      variant="primary"
                      size="lg"
                      className="w-full mt-4"
                      onClick={() => {
                        setPaymentData({
                          ...paymentData,
                          invoiceID: invoice.invoiceID,
                          amount: invoice.balanceDue?.toString() || "0",
                        });
                        setShowPaymentModal(true);
                      }}
                      icon={<CreditCard size={20} />}
                    >
                      Process Payment
                    </Button>
                  )}
              </div>
            </Card>

            {/* Payment History */}
            <Card>
              <h3 className="text-lg font-bold mb-4 flex items-center gap-2">
                <FileText size={20} />
                Payment History
              </h3>
              {payments.length === 0 ? (
                <p className="text-gray-500 text-center py-8">
                  No payments yet
                </p>
              ) : (
                <div className="space-y-3">
                  {payments.map((payment) => (
                    <div
                      key={payment.transactionID}
                      className="p-3 bg-gray-50 rounded-lg"
                    >
                      <div className="flex justify-between items-start mb-1">
                        <span className="text-sm font-medium">
                          {payment.paymentMethod}
                        </span>
                        <span className="font-bold text-green-600">
                          LKR {payment.amount.toLocaleString()}
                        </span>
                      </div>
                      <p className="text-xs text-gray-600">
                        {format(
                          new Date(payment.transactionDate),
                          "MMM dd, yyyy"
                        )}
                      </p>
                    </div>
                  ))}
                </div>
              )}
            </Card>
          </div>
        )}

        {/* Payment Modal */}
        <Modal
          isOpen={showPaymentModal}
          onClose={() => setShowPaymentModal(false)}
          title="Process Payment"
        >
          <form onSubmit={handleProcessPayment} className="space-y-4">
            <div className="p-4 bg-blue-50 rounded-lg">
              <p className="text-sm text-blue-900 font-medium">
                Balance Due: LKR {fmt(invoice?.balanceDue ?? balanceDueCalc)}
              </p>
            </div>

            <div>
              <label className="label">Payment Method</label>
              <select
                value={paymentData.paymentMethod}
                onChange={(e) =>
                  setPaymentData({
                    ...paymentData,
                    paymentMethod: e.target.value as PaymentMethod,
                  })
                }
                className="input-field"
                required
              >
                <option value="Cash">Cash</option>
                <option value="Card">Credit/Debit Card</option>
                <option value="Online">Online Transfer</option>
                <option value="Other">Other</option>
              </select>
            </div>

            <Input
              label="Payment Amount (LKR)"
              type="number"
              step="0.01"
              min="0.01"
              max={invoice?.balanceDue ?? balanceDueCalc}
              value={paymentData.amount}
              onChange={(e) =>
                setPaymentData({ ...paymentData, amount: e.target.value })
              }
              required
            />

            <div className="flex gap-3 pt-4">
              <Button
                type="submit"
                variant="success"
                className="flex-1"
                icon={<DollarSign size={20} />}
              >
                Confirm Payment
              </Button>
              <Button
                type="button"
                variant="secondary"
                onClick={() => setShowPaymentModal(false)}
              >
                Cancel
              </Button>
            </div>
          </form>
        </Modal>
      </div>
    </MainLayout>
  );
};

export default BillingPage;
